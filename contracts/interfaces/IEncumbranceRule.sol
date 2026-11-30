// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';

/**
 * @title IEncumbranceRule
 * @notice Keeps a holder's balance at or above what it has pledged in one `LienAgent` and its frozen amount together. A
 *         movement that would leave the sender with less is rejected with `Reasons.ENCUMBERED`
 * @dev Judges every kind that has a sender, FORCED included: the token's own agent closes a lien with
 *      `ILienAgent.cancel` before it takes pledged tokens, and lowers a freeze before it takes free tokens from a
 *      pledgor, and the lien agent lowers a lien before it moves a seized amount, so none needs an exception and the
 *      decision never reads the operator. A mint has no sender, a move to oneself changes no balance, and a move of
 *      nothing moves nothing; none is judged. The rule keeps no state: it reads the sender's pledged
 *      total from the agent and the frozen amount from the token, view calls, and the balance from the context. It has
 *      no account-level opinion: the bound is quantitative
 */
interface IEncumbranceRule is IComplianceRule {
  /**
   * @notice The lien agent whose pledged totals the rule reads. It created the rule
   * @return _agent The agent's address
   */
  // getter of an UPPER_SNAKE immutable
  // solhint-disable-next-line style-guide-casing
  function AGENT() external view returns (address _agent);
}
