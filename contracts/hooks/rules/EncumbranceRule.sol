// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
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
   *      unfrozen balance is while part of a balance is frozen. The operator and the kind are not read
   */
  function check(
    IERC8473Policy.TransferContext calldata _ctx
  ) external view returns (bytes32 _reason) {
    // A mint has no sender, and a move to oneself leaves the balance where it was.
    if (_ctx.from == address(0) || _ctx.from == _ctx.to) return Reasons.TRANSFER_OK;
    uint256 _pledged = ILienAgent(AGENT).pledgedOf(_ctx.token, _ctx.from);
    // Compares a pledged total with zero: a sender with no lien is not judged.
    // slither-disable-next-line incorrect-equality
    if (_pledged == 0) return Reasons.TRANSFER_OK;
    // The sender's pre-transfer balance is the first word of `data`.
    uint256 _fromBalance = abi.decode(_ctx.data, (uint256));
    if (_ctx.amount > _fromBalance) return Reasons.ENCUMBERED;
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
