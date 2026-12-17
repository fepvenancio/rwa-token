// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {ERC165Checker} from '@openzeppelin/contracts/utils/introspection/ERC165Checker.sol';

import {IComplianceHook} from 'interfaces/IComplianceHook.sol';
import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IEncumbranceRule} from 'interfaces/IEncumbranceRule.sol';
import {ILienAgent} from 'interfaces/ILienAgent.sol';
import {IPolicyGated} from 'interfaces/IPolicyGated.sol';

import {EncumbranceRule} from 'contracts/hooks/rules/EncumbranceRule.sol';

/**
 * @title LienAgent
 * @notice Liens on tokens that stay in their holder's wallet, as specified in `ILienAgent`
 * @dev Immutable, with no storage but the liens, `pledgedOf`, and `pledgedTotal`. It holds no tokens. Every function
 *      writes its state and emits before its one call that can change state elsewhere, the token's `forcedTransfer` at
 *      the end of `seize`; every other call out is a view. So it needs no reentrancy guard: a token that calls back
 *      from inside a seizure finds the lien already lowered. It has no pause of its own: a seizure is refused while
 *      the token is paused
 */
contract LienAgent is ILienAgent {
  /// @inheritdoc ILienAgent
  bytes32 public constant AGENT_ROLE = keccak256('AGENT_ROLE');

  /// @inheritdoc ILienAgent
  IEncumbranceRule public immutable RULE;

  /// @inheritdoc ILienAgent
  uint256 public lienCount;

  /// @inheritdoc ILienAgent
  mapping(address _token => mapping(address _pledgor => uint256 _amount)) public pledgedOf;

  /// @inheritdoc ILienAgent
  mapping(address _token => uint256 _amount) public pledgedTotal;

  /// @notice The liens; a closed one is deleted
  mapping(uint256 _lienId => Lien _lien) internal _liens;

  /// @notice Deploys the agent and its rule, which names this contract for good
  constructor() {
    RULE = new EncumbranceRule();
  }

  /// @inheritdoc ILienAgent
  function pledge(
    address _token,
    uint256 _amount,
    address _beneficiary
  ) external returns (uint256 _lienId) {
    if (_token == address(0) || _amount == 0) revert LienAgent_InvalidValue();
    _checkAccount(_beneficiary);
    _book(_token, msg.sender, _amount);
    _lienId = ++lienCount;
    _liens[_lienId] = Lien({token: _token, pledgor: msg.sender, beneficiary: _beneficiary, amount: _amount});
    emit LienOpened(_lienId, _token, msg.sender, _beneficiary, _amount);
  }

  /// @inheritdoc ILienAgent
  function increase(
    uint256 _lienId,
    uint256 _amount
  ) external {
    (Lien storage _lien, address _pledgor) = _open(_lienId);
    if (msg.sender != _pledgor) revert LienAgent_Unauthorized(msg.sender);
    if (_amount == 0) revert LienAgent_InvalidValue();
    _book(_lien.token, msg.sender, _amount);
    _lien.amount += _amount;
    emit LienIncreased(_lienId, _amount);
  }

  /// @inheritdoc ILienAgent
  function release(
    uint256 _lienId,
    uint256 _amount
  ) external {
    (Lien storage _lien, address _pledgor) = _open(_lienId);
    if (msg.sender != _lien.beneficiary) revert LienAgent_Unauthorized(msg.sender);
    _lower(_lienId, _lien, _lien.token, _pledgor, _amount);
    emit LienReleased(_lienId, _amount);
  }

  /// @inheritdoc ILienAgent
  function seize(
    uint256 _lienId,
    uint256 _amount
  ) external {
    (Lien storage _lien, address _pledgor) = _open(_lienId);
    if (msg.sender != _lien.beneficiary) revert LienAgent_Unauthorized(msg.sender);
    address _token = _lien.token;
    _lower(_lienId, _lien, _token, _pledgor, _amount);
    emit LienSeized(_lienId, msg.sender, _amount);

    // The token judges the seizure as the plain transfer it stands for, with the lien already lowered, so its policy
    // decides and a forced transfer's exemptions open nothing. Both calls go to the token the pledgor named.
    (bool _ok, bytes32 _reason) = IPolicyGated(_token).canTransferWithReason(_pledgor, msg.sender, _amount);
    if (!_ok) revert LienAgent_SeizureRefused(_reason);
    // A gated token answers true or reverts. Anything else that answers false has moved nothing.
    if (!IPolicyGated(_token).forcedTransfer(_pledgor, msg.sender, _amount)) revert LienAgent_NotMoved();
  }

  /// @inheritdoc ILienAgent
  function assign(
    uint256 _lienId,
    address _newBeneficiary
  ) external {
    (Lien storage _lien,) = _open(_lienId);
    if (msg.sender != _lien.beneficiary) revert LienAgent_Unauthorized(msg.sender);
    _checkAccount(_newBeneficiary);
    _lien.beneficiary = _newBeneficiary;
    emit LienAssigned(_lienId, msg.sender, _newBeneficiary);
  }

  /// @inheritdoc ILienAgent
  function cancel(
    uint256 _lienId
  ) external {
    (Lien storage _lien, address _pledgor) = _open(_lienId);
    (address _token, uint256 _amount) = (_lien.token, _lien.amount);
    // The token is asked who its agent is, as the other legos ask their vault. A token with no such role reverts here.
    if (!IAccessControl(_token).hasRole(AGENT_ROLE, msg.sender)) revert LienAgent_Unauthorized(msg.sender);
    pledgedOf[_token][_pledgor] -= _amount;
    pledgedTotal[_token] -= _amount;
    delete _liens[_lienId];
    emit LienCancelled(_lienId, _amount, msg.sender);
  }

  /// @inheritdoc ILienAgent
  function isEnforced(
    address _token
  ) external view returns (bool _enforced) {
    _enforced = _isEnforced(_token);
  }

  /// @inheritdoc ILienAgent
  function firstUnenforcedToken(
    address[] calldata _tokens
  ) external view returns (address _token) {
    uint256 _length = _tokens.length;
    for (uint256 _i; _i < _length;) {
      address _listed = _tokens[_i];
      if (pledgedTotal[_listed] != 0 && !_isEnforced(_listed)) return _listed;
      unchecked {
        ++_i;
      }
    }
  }

  /// @inheritdoc ILienAgent
  function lienOf(
    uint256 _lienId
  ) external view returns (Lien memory _lien) {
    _lien = _liens[_lienId];
  }

  /**
   * @notice Adds to a holder's pledged total, or reverts if a lien would not hold on the token, the token says the
   *         holder cannot send, or the holder's balance does not cover the total
   * @param _token The token
   * @param _pledgor The holder
   * @param _amount The amount to add
   */
  function _book(
    address _token,
    address _pledgor,
    uint256 _amount
  ) internal {
    if (!_isEnforced(_token)) revert LienAgent_NotEnforced(_token);
    // A holder the token would not let send opens no lien: the token's agent stops it first, then acts on it.
    if (!IPolicyGated(_token).canSend(_pledgor)) revert LienAgent_CannotSend(_pledgor);
    uint256 _pledged = pledgedOf[_token][_pledgor];
    uint256 _balance = IERC20(_token).balanceOf(_pledgor);
    uint256 _unpledged = _balance > _pledged ? _balance - _pledged : 0;
    if (_amount > _unpledged) revert LienAgent_ExceedsUnpledged(_pledgor, _amount, _unpledged);
    pledgedOf[_token][_pledgor] = _pledged + _amount;
    pledgedTotal[_token] += _amount;
  }

  /**
   * @notice Takes an amount off a lien and off its pledgor's total, and closes a lien that holds nothing
   * @param _lienId The lien
   * @param _lien The lien, in storage
   * @param _token The lien's token
   * @param _pledgor The lien's pledgor
   * @param _amount The amount, not zero and not above what the lien holds
   */
  function _lower(
    uint256 _lienId,
    Lien storage _lien,
    address _token,
    address _pledgor,
    uint256 _amount
  ) internal {
    if (_amount == 0) revert LienAgent_InvalidValue();
    uint256 _held = _lien.amount;
    if (_amount > _held) revert LienAgent_ExceedsLien(_lienId, _amount, _held);
    pledgedOf[_token][_pledgor] -= _amount;
    pledgedTotal[_token] -= _amount;
    if (_amount == _held) {
      delete _liens[_lienId];
    } else {
      unchecked {
        _lien.amount = _held - _amount;
      }
    }
  }

  /**
   * @notice A lien that exists and holds something, or a revert
   * @param _lienId The lien
   * @return _lien It, in storage
   * @return _pledgor Its pledgor
   */
  function _open(
    uint256 _lienId
  ) internal view returns (Lien storage _lien, address _pledgor) {
    _lien = _liens[_lienId];
    _pledgor = _lien.pledgor;
    if (_pledgor == address(0)) revert LienAgent_NoLien(_lienId);
  }

  /**
   * @notice Whether a lien on a token holds now
   * @dev A reverting token or hook, or an address with no code, reads as not enforced without reverting: the ERC-165
   *      question comes first and covers a token with no code, the hook's code length is checked before asking it for
   *      its rules, and the catch blocks answer false. Malformed ABI returndata from an untrusted token or hook is not
   *      caught by `try/catch`
   * @param _token The token
   * @return _enforced True if the token is a fungible gated token, its hook lists `RULE`, and this contract holds its
   *         `AGENT_ROLE`
   */
  function _isEnforced(
    address _token
  ) internal view returns (bool _enforced) {
    if (!ERC165Checker.supportsInterface(_token, type(IPolicyGated).interfaceId)) return false;
    // aderyn-ignore-next-line(empty-block)
    try IAccessControl(_token).hasRole(AGENT_ROLE, address(this)) returns (bool _holdsRole) {
      if (!_holdsRole) return false;
    } catch {
      return false;
    }
    // aderyn-ignore-next-line(empty-block)
    try IPolicyGated(_token).policy() returns (address _hook) {
      if (_hook.code.length == 0) return false;
      // aderyn-ignore-next-line(empty-block)
      try IComplianceHook(_hook).rules(_token) returns (IComplianceRule[] memory _list) {
        uint256 _length = _list.length;
        for (uint256 _i; _i < _length;) {
          if (address(_list[_i]) == address(RULE)) return true;
          unchecked {
            ++_i;
          }
        }
      } catch {}
    } catch {}
  }

  /**
   * @notice Reverts for the zero address and for this contract, neither of which could ever act on a lien
   * @param _account The account
   */
  function _checkAccount(
    address _account
  ) internal view {
    if (_account == address(0) || _account == address(this)) revert LienAgent_InvalidValue();
  }
}
