// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC7943Fungible} from 'interfaces/IERC7943Fungible.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IEncumbranceRule} from 'interfaces/IEncumbranceRule.sol';
import {ILienAgent} from 'interfaces/ILienAgent.sol';

import {BaseRule} from 'contracts/hooks/BaseRule.sol';

/**
 * @title EncumbranceRule
 * @notice Keeps a holder's balance at or above what it has pledged in one lien agent, as specified in
 *         `IEncumbranceRule`
 * @dev Holds no state: the pledged totals are the agent's, so the rule's codehash pins the agent that created it and
 *      nothing here can be configured. A movement costs one call to the agent, and no more for a sender that has
 *      pledged nothing
 */
contract EncumbranceRule is BaseRule, IEncumbranceRule {
  /// @inheritdoc IEncumbranceRule
  address public immutable AGENT;

  /// @notice Deploys the rule for the lien agent that creates it
  constructor() {
    AGENT = msg.sender;
  }

  /**
   * @inheritdoc IComplianceRule
   * @dev The balance before the move is read from `data`, and compared before anything is subtracted, so no amount
   *      makes this revert: an amount above the balance of a sender with a lien is refused, as an amount above the
   *      unfrozen balance is while part of a balance is frozen. For every kind, FORCED included, the sender's frozen
   *      amount adds to its pledged total: an enforcement move takes free tokens before frozen ones, so without this it
   *      could leave the freeze over pledged tokens and stop every seizure of that lien. The token's agent lowers a freeze
   *      before it moves free tokens from a pledgor, or cancels the lien. A move of nothing is not judged, as a probe of
   *      nothing asks. The operator is not read
   */
  function check(
    IERC8473Policy.TransferContext calldata _ctx
  ) external view returns (bytes32 _reason) {
    // A mint has no sender, a move to oneself leaves the balance where it was, and a move of nothing moves nothing.
    if (_ctx.amount == 0 || _ctx.from == address(0) || _ctx.from == _ctx.to) return Reasons.TRANSFER_OK;
    uint256 _pledged = ILienAgent(AGENT).pledgedOf(_ctx.token, _ctx.from);
    // Compares a pledged total with zero: a sender with no lien is not judged.
    // slither-disable-next-line incorrect-equality
    if (_pledged == 0) return Reasons.TRANSFER_OK;
    // The sender's pre-transfer balance is the first word of `data`.
    uint256 _fromBalance = abi.decode(_ctx.data, (uint256));
    if (_ctx.amount > _fromBalance) return Reasons.ENCUMBERED;
    uint256 _frozen = IERC7943Fungible(_ctx.token).getFrozenTokens(_ctx.from);
    // A frozen amount may be set above any balance: compared before it is added, so nothing overflows.
    if (_frozen > type(uint256).max - _pledged) return Reasons.ENCUMBERED;
    _pledged += _frozen;
    unchecked {
      if (_fromBalance - _ctx.amount < _pledged) return Reasons.ENCUMBERED;
    }
    _reason = Reasons.TRANSFER_OK;
  }

  /// @inheritdoc IComplianceRule
  function ruleId() external pure returns (bytes32 _ruleId) {
    _ruleId = keccak256('EncumbranceRule.v1');
  }

  /// @inheritdoc BaseRule
  function supportsInterface(
    bytes4 _interfaceId
  ) public view override returns (bool _supported) {
    _supported = _interfaceId == type(IEncumbranceRule).interfaceId || super.supportsInterface(_interfaceId);
  }
}
