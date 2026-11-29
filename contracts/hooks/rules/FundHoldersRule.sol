// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {ERC165Checker} from '@openzeppelin/contracts/utils/introspection/ERC165Checker.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceHook} from 'interfaces/IComplianceHook.sol';
import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IFund} from 'interfaces/IFund.sol';
import {IFundHoldersRule} from 'interfaces/IFundHoldersRule.sol';

import {BaseRule} from 'contracts/hooks/BaseRule.sol';

/**
 * @title FundHoldersRule
 * @notice Caps the number of distinct investors across the classes of one fund, as specified in `IFundHoldersRule`
 * @dev Holds no state of its own: every read and write goes to the fund, so replacing this rule keeps the count. A
 *      replaced rule rejects every movement until the classes' hooks list the new one.
 *      `check` reads the fund once, with `admission`, and reads it again for the sender only when the cap is already
 *      full. `after_` reads the balances from before the move in `data`, and works out what it changed
 */
contract FundHoldersRule is BaseRule, IFundHoldersRule {
  /// @inheritdoc IFundHoldersRule
  IFund public immutable FUND;

  /**
   * @notice Deploys the rule
   * @param _fund The fund whose investors the rule counts
   */
  constructor(
    IFund _fund
  ) {
    if (address(_fund) == address(0)) revert FundHoldersRule_ZeroAddress();
    FUND = _fund;
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev Leaves a sender whose balance reached zero, then joins a receiver whose class balance went from zero to
   *      positive, so a net-zero move at a full fund never shows the count above the cap. A movement to a holder of the
   *      class, or from one who keeps a balance, writes nothing. The fund ignores the class itself and reverts for a
   *      token that is not a registered class
   */
  function after_(
    IERC8473Policy.TransferContext calldata _ctx
  ) external override(BaseRule, IComplianceRule) onlyHook(_ctx) {
    if (_ctx.amount == 0 || _ctx.from == _ctx.to) return;
    (uint256 _fromBalance, uint256 _toBalance) = abi.decode(_ctx.data, (uint256, uint256));
    // Exact equalities are the holder definition: the receiver holds the class only if its balance before the move
    // was 0, and the sender leaves it if the move takes its whole balance (balance after == 0).
    // slither-disable-start incorrect-equality
    if (_ctx.from != address(0) && _fromBalance == _ctx.amount) FUND.leave(_ctx.token, _ctx.from);
    if (_ctx.to != address(0) && _toBalance == 0) FUND.join(_ctx.token, _ctx.to);
    // slither-disable-end incorrect-equality
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev The fund's count is derived from the class's movements, and it is kept across installations on purpose, so
   *      here the rule confirms it is current: the class has no supply and the fund has not registered it, so nobody
   *      was ever counted for it, or the policy the token consulted until now listed this rule or another rule of the
   *      same fund for it. Such a rule counted every movement while the fund had it installed and refused every
   *      movement while it did not, so none went unseen. Otherwise it refuses to go live. A registered class with no
   *      supply is not enough: its holders may have left while it did not list the rule, and the fund still counts
   *      them. So a registered class that drops the rule does not take it back. It writes nothing, so anyone may
   *      call it
   */
  function onInstall(
    address _token,
    address _previousPolicy
  ) external view override(BaseRule, IComplianceRule) {
    // Compares a supply with zero: an empty class has no investor to count, if the fund never counted one for it.
    // slither-disable-next-line incorrect-equality
    if (IERC20(_token).totalSupply() == 0 && !_isRegistered(_token)) return;
    if (_previousPolicy != address(0)) {
      IComplianceRule[] memory _listed = IComplianceHook(_previousPolicy).rules(_token);
      uint256 _length = _listed.length;
      for (uint256 _i; _i < _length;) {
        address _listedRule = address(_listed[_i]);
        // The other rules of a list have no `FUND()`: only one that answers this rule's interface is asked.
        if (
          _listedRule == address(this)
            || (ERC165Checker.supportsInterface(_listedRule, type(IFundHoldersRule).interfaceId)
              && IFundHoldersRule(_listedRule).FUND() == FUND)
        ) return;
        unchecked {
          ++_i;
        }
      }
    }
    revert FundHoldersRule_CountNotCurrent(_token);
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev Uses pre-movement balances. The cheap tests come first, and the sender is read only when the cap is full
   */
  function check(
    IERC8473Policy.TransferContext calldata _ctx
  ) external view returns (bytes32 _reason) {
    (uint256 _index, uint256 _held, bool _exempt, uint256 _count, uint256 _cap, address _installed) =
      FUND.admission(_ctx.token, _ctx.to);
    // An unregistered token, or a rule the fund has replaced: reject everything, so a retired rule never says yes in a
    // pre-flight while its `after_` would be refused.
    if (_index == 0 || _installed != address(this)) return Reasons.NOT_FUND_CLASS;

    // Not a new investor: nothing to count, or the receiver is already counted or never counted. FORCED is exempt from
    // the cap and still counted in `after_`. The class itself is the 7540 escrow.
    if (
      _ctx.amount == 0 || _ctx.from == _ctx.to || _ctx.to == address(0)
        || _ctx.kind == IERC8473Policy.TransferKind.FORCED || _ctx.to == _ctx.token || _exempt || _held != 0
    ) return Reasons.TRANSFER_OK;

    // Below the cap a new investor fits without checking whether its entity is already counted.
    // When `_cap == 0`, `_count < _cap` is false, so an already-counted entity is still admitted below.
    if (_count < _cap) return Reasons.TRANSFER_OK;
    // The receiver holds nothing, but its investor may already be counted through another address.
    if (FUND.countedWith(_ctx.to) != 0) return Reasons.TRANSFER_OK;
    if (_cap == 0) return Reasons.MAX_HOLDERS;
    // At the cap a new investor needs a free slot. Above a lowered cap there is none, net zero or not.
    if (_count == _cap && _senderLeavesFund(_ctx, _index)) return Reasons.TRANSFER_OK;
    _reason = Reasons.MAX_HOLDERS;
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev The cap is a rule about a movement, not an account (ERC-7943 keeps quantitative rules out of the account
   *      questions), so it is `check`'s alone. A token that is not a registered class of the fund, or a rule the fund has
   *      replaced, rejects every movement (`NOT_FUND_CLASS`), so no account can receive
   */
  function checkReceive(
    address _token,
    address _account
  ) external view override(BaseRule, IComplianceRule) returns (bytes32 _reason) {
    _reason = _classReason(_token, _account);
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev As `checkReceive`: nothing can move on a token that is not the fund's class under this rule
   */
  function checkSend(
    address _token,
    address _account
  ) external view override(BaseRule, IComplianceRule) returns (bytes32 _reason) {
    _reason = _classReason(_token, _account);
  }

  /// @inheritdoc IComplianceRule
  function ruleId() external pure returns (bytes32 _ruleId) {
    _ruleId = keccak256('FundHoldersRule.v1');
  }

  /// @inheritdoc BaseRule
  function supportsInterface(
    bytes4 _interfaceId
  ) public view override returns (bool _supported) {
    _supported = _interfaceId == type(IFundHoldersRule).interfaceId || super.supportsInterface(_interfaceId);
  }

  /// @inheritdoc BaseRule
  function wantsAfter() public pure override(BaseRule, IComplianceRule) returns (bool _wantsAfter) {
    _wantsAfter = true;
  }

  /**
   * @notice Whether the token is a registered class of the fund and this is the fund's installed rule
   * @param _token The token
   * @param _account Any account; the fund is read for it only because `admission` takes one
   * @return _reason `TRANSFER_OK`, or `NOT_FUND_CLASS`
   */
  function _classReason(
    address _token,
    address _account
  ) internal view returns (bytes32 _reason) {
    // The class number and the installed rule are the only fields used.
    // slither-disable-next-line unused-return
    (uint256 _index,,,,, address _installed) = FUND.admission(_token, _account);
    _reason = (_index == 0 || _installed != address(this)) ? Reasons.NOT_FUND_CLASS : Reasons.TRANSFER_OK;
  }

  /**
   * @notice Whether the fund has registered a token as one of its classes
   * @param _token The token
   * @return _registered True if it has a class number
   */
  function _isRegistered(
    address _token
  ) internal view returns (bool _registered) {
    // The class number is the only field used; the fund is read for no account in particular.
    // slither-disable-next-line unused-return
    (uint256 _index,,,,,) = FUND.admission(_token, address(0));
    _registered = _index != 0;
  }

  /**
   * @notice Whether the movement empties the sender's only class, so the sender stops being an investor
   * @dev False for a mint (no sender), for the class itself, for an exempt sender (never counted, so it frees no slot),
   *      and for a sender who holds another class or keeps a balance in this one
   * @param _ctx The movement context
   * @param _index The class number of the token
   * @return _leaves True if the sender leaves the fund
   */
  function _senderLeavesFund(
    IERC8473Policy.TransferContext calldata _ctx,
    uint256 _index
  ) internal view returns (bool _leaves) {
    if (_ctx.from == address(0) || _ctx.from == _ctx.token) return false;
    // Only the sender's classes and exemption are needed; the index, count and cap were read for the receiver.
    // slither-disable-next-line unused-return
    (, uint256 _fromHeld, bool _fromExempt,,,) = FUND.admission(_ctx.token, _ctx.from);
    if (_fromExempt || _fromHeld != 1 << (_index - 1)) return false;
    // The exact equality is the definition of "sender leaves" (balance == amount); see after_.
    (uint256 _fromBalance,) = abi.decode(_ctx.data, (uint256, uint256));
    if (_fromBalance != _ctx.amount) return false;
    // The address leaves; its investor leaves only if this is its last counted address. Asked about the key the sender
    // was counted under, which `leave` lowers, never the registry's current one.
    // slither-disable-next-line incorrect-equality
    _leaves = FUND.countedWith(_ctx.from) == 1;
  }
}
