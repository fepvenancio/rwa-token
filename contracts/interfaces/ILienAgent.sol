// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IEncumbranceRule} from 'interfaces/IEncumbranceRule.sol';

/**
 * @title ILienAgent
 * @notice Liens on tokens that stay in their holder's wallet. A holder pledges an amount to a beneficiary, who alone
 *         decides whether it is freed or taken. While it is pledged the holder cannot move it
 * @dev The contract is immutable and has no role table. Nothing is held here: the pledgor stays the holder of record,
 *      so a distribution, a fund's count and a minimum position see it as before. Two things make a lien hold on a
 *      token, and both are the token's timelock's to give and to take back: the token's hook lists this contract's
 *      `RULE`, which refuses any movement that would leave a sender with less than its pledged total, and this
 *      contract holds the token's `AGENT_ROLE`, with which it moves a seized amount. `isEnforced` says whether both
 *      are so. The only call this contract makes with that role is `forcedTransfer(pledgor, beneficiary, amount)`
 *      in `seize`, for an amount just taken off that lien, and only after the token has said a plain transfer of it
 *      would pass, so a seizure obeys the token's policy as a transfer does. A default is a fact off-chain that the
 *      contract cannot judge, so a beneficiary may take what its lien holds at any time, and a pledgor trusts it with
 *      that amount and no more. Fungible tokens only
 */
interface ILienAgent {
  /*///////////////////////////////////////////////////////////////
                            STRUCTS
  //////////////////////////////////////////////////////////////*/

  /**
   * @notice One lien
   * @param token The token pledged
   * @param pledgor Who pledged it, and in whose wallet it stays
   * @param beneficiary Who may release it, take it or hand the lien on
   * @param amount What the lien holds now
   */
  struct Lien {
    address token;
    address pledgor;
    address beneficiary;
    uint256 amount;
  }

  /*///////////////////////////////////////////////////////////////
                            EVENTS
  //////////////////////////////////////////////////////////////*/

  /**
   * @notice Emitted when a holder opens a lien
   * @param _lienId The lien
   * @param _token The token
   * @param _pledgor The holder
   * @param _beneficiary The beneficiary
   * @param _amount The amount pledged
   */
  event LienOpened(
    uint256 indexed _lienId, address indexed _token, address indexed _pledgor, address _beneficiary, uint256 _amount
  );

  /**
   * @notice Emitted when a pledgor adds to its lien
   * @param _lienId The lien
   * @param _amount The amount added
   */
  event LienIncreased(uint256 indexed _lienId, uint256 _amount);

  /**
   * @notice Emitted when a beneficiary frees pledged tokens
   * @param _lienId The lien
   * @param _amount The amount freed
   */
  event LienReleased(uint256 indexed _lienId, uint256 _amount);

  /**
   * @notice Emitted when a beneficiary takes pledged tokens
   * @param _lienId The lien
   * @param _beneficiary The beneficiary, which received them
   * @param _amount The amount taken
   */
  event LienSeized(uint256 indexed _lienId, address indexed _beneficiary, uint256 _amount);

  /**
   * @notice Emitted when a beneficiary hands its lien to another account
   * @param _lienId The lien
   * @param _previousBeneficiary The beneficiary until now
   * @param _newBeneficiary The beneficiary from now on
   */
  event LienAssigned(uint256 indexed _lienId, address indexed _previousBeneficiary, address indexed _newBeneficiary);

  /**
   * @notice Emitted when a token's agent closes a lien
   * @param _lienId The lien, closed by this
   * @param _amount What it held
   * @param _agent The agent
   */
  event LienCancelled(uint256 indexed _lienId, uint256 _amount, address indexed _agent);

  /*///////////////////////////////////////////////////////////////
                            ERRORS
  //////////////////////////////////////////////////////////////*/

  /// @notice Thrown for a zero address, a zero amount, or this contract named as a beneficiary
  error LienAgent_InvalidValue();

  /**
   * @notice Thrown when a lien does not exist, or holds nothing any more
   * @param _lienId The lien
   */
  error LienAgent_NoLien(uint256 _lienId);

  /**
   * @notice Thrown when the caller is not the account the function is for
   * @param _caller The caller
   */
  error LienAgent_Unauthorized(address _caller);

  /**
   * @notice Thrown when an amount is more than the lien holds
   * @param _lienId The lien
   * @param _amount The amount asked for
   * @param _held What the lien holds
   */
  error LienAgent_ExceedsLien(uint256 _lienId, uint256 _amount, uint256 _held);

  /**
   * @notice Thrown when a pledge names a token on which a lien would not hold
   * @param _token The token
   */
  error LienAgent_NotEnforced(address _token);

  /**
   * @notice Thrown when a holder pledges while the token says it cannot send
   * @param _pledgor The holder
   */
  error LienAgent_CannotSend(address _pledgor);

  /**
   * @notice Thrown when a holder pledges more than the part of its balance that is not pledged yet
   * @param _pledgor The holder
   * @param _amount The amount it tried to pledge
   * @param _unpledged Its balance less what it has pledged already
   */
  error LienAgent_ExceedsUnpledged(address _pledgor, uint256 _amount, uint256 _unpledged);

  /**
   * @notice Thrown when the token's policy would refuse a transfer of the seized amount from the pledgor to the
   *         beneficiary
   * @param _reason The token's reason code
   */
  error LienAgent_SeizureRefused(bytes32 _reason);

  /// @notice Thrown when the token's `forcedTransfer` answers false for a seized amount, instead of moving it
  error LienAgent_NotMoved();

  /*///////////////////////////////////////////////////////////////
                            LOGIC
  //////////////////////////////////////////////////////////////*/

  /**
   * @notice Pledges part of the caller's balance to a beneficiary, under a new lien
   * @dev Nothing moves. Reverts unless `isEnforced(_token)`, unless the token's `canSend` is true for the caller, and
   *      unless the caller's balance covers what it has pledged already and `_amount`. So no lien is opened while the
   *      token is paused, or by a holder that is frozen, blocked or inside a lockup: a lien binds the token's own
   *      agent and burner until it is cancelled, and a holder they are about to act on must not be able to open one.
   *      A frozen amount is not counted: a lien and a frozen amount overlap, and a seizure cannot take frozen tokens.
   *      On a token whose policy refuses every plain transfer, as `ExecutedOnlyRule` does, a pledge is taken and no
   *      seizure ever passes: such a token must not be given this contract
   * @param _token The token
   * @param _amount The amount, not zero
   * @param _beneficiary Who decides over it, not zero and not this contract
   * @return _lienId The new lien; the first is 1
   */
  function pledge(
    address _token,
    uint256 _amount,
    address _beneficiary
  ) external returns (uint256 _lienId);

  /**
   * @notice Adds to a lien, under the checks of `pledge`. Only its pledgor
   * @param _lienId The lien
   * @param _amount The amount to add, not zero
   */
  function increase(
    uint256 _lienId,
    uint256 _amount
  ) external;

  /**
   * @notice Frees pledged tokens. Only the lien's beneficiary
   * @dev Nothing moves: the pledgor can move them again. A lien that holds nothing afterwards is closed
   * @param _lienId The lien
   * @param _amount The amount, not zero and not above what the lien holds
   */
  function release(
    uint256 _lienId,
    uint256 _amount
  ) external;

  /**
   * @notice Takes pledged tokens. Only the lien's beneficiary, at any time
   * @dev Lowers the lien, asks the token whether a plain transfer of `_amount` from the pledgor to the beneficiary
   *      would pass, and reverts with the token's reason if not: the pause, a freeze, a lockup, a frozen amount, the
   *      credential and the minimum position all apply. Then it moves the amount with the token's `forcedTransfer`,
   *      which the pledgor cannot revoke as it could an allowance. A beneficiary the policy refuses can `assign` the
   *      lien to an account it admits. A lien that holds nothing afterwards is closed
   * @param _lienId The lien
   * @param _amount The amount, not zero and not above what the lien holds
   */
  function seize(
    uint256 _lienId,
    uint256 _amount
  ) external;

  /**
   * @notice Hands a lien to another beneficiary. Only the lien's beneficiary
   * @param _lienId The lien
   * @param _newBeneficiary The beneficiary from now on, not zero and not this contract
   */
  function assign(
    uint256 _lienId,
    address _newBeneficiary
  ) external;

  /**
   * @notice Closes a lien, whatever it holds. Only an account that holds the token's `AGENT_ROLE`, asked of the
   *         token at call time
   * @dev The enforcement path. Nothing moves: the tokens are in the pledgor's wallet, and once the lien is closed the
   *      token's own forced transfer and enforcement burn can reach them, which `RULE` refuses while they are
   *      pledged. On a token that has no such role the call reverts
   * @param _lienId The lien
   */
  function cancel(
    uint256 _lienId
  ) external;

  /*///////////////////////////////////////////////////////////////
                            VIEWS
  //////////////////////////////////////////////////////////////*/

  /**
   * @notice The role this contract needs on a token, and whose holders may `cancel`
   * @return _role `keccak256('AGENT_ROLE')`
   */
  // getter of an UPPER_SNAKE constant
  // solhint-disable-next-line style-guide-casing
  function AGENT_ROLE() external view returns (bytes32 _role);

  /**
   * @notice The rule a token's hook must list for a lien to hold. Created by this contract's constructor
   * @return _rule The rule
   */
  // getter of an UPPER_SNAKE immutable
  // solhint-disable-next-line style-guide-casing
  function RULE() external view returns (IEncumbranceRule _rule);

  /**
   * @notice Whether a lien on a token holds now: the token answers `IPolicyGated` through ERC-165, its hook lists
   *         `RULE` for it, and this contract holds its `AGENT_ROLE`
   * @dev The monitor's view. A reverting token or hook, or an address with no code, reads as not enforced without
   *      reverting. Malformed ABI returndata from an untrusted token or hook is not caught by `try/catch` (same
   *      boundary as `Fund._listsInstalledRule`: the caller passes tokens it trusts). A lien opened while this was true
   *      stays in the books when it turns false, and then binds nobody until it is true again
   * @param _token The token
   * @return _enforced True if both hold
   */
  function isEnforced(
    address _token
  ) external view returns (bool _enforced);

  /**
   * @notice Walks `_tokens` in the order given and returns the first token with `pledgedTotal` above zero and
   *         `isEnforced` false, or `address(0)`
   * @dev The monitor's single call, over the caller's token list. A token whose liens are all closed is not reported. A
   *      reverting token or hook, or an address with no code, reads as not enforced without reverting, while malformed
   *      ABI returndata from an untrusted token or hook is not caught by `try/catch` (same boundary as
   *      `Fund._listsInstalledRule`: the caller passes tokens it trusts). It stops nothing: it names the token to look at
   * @param _tokens The tokens to check, in the order given
   * @return _token The first unenforced token with an open lien, or `address(0)`
   */
  function firstUnenforcedToken(
    address[] calldata _tokens
  ) external view returns (address _token);

  /**
   * @notice How many liens were ever opened; their ids run from 1 to this
   * @return _count The count
   */
  function lienCount() external view returns (uint256 _count);

  /**
   * @notice A lien
   * @param _lienId The lien
   * @return _lien It; all zero for one that never existed or is closed
   */
  function lienOf(
    uint256 _lienId
  ) external view returns (Lien memory _lien);

  /**
   * @notice What one holder has pledged of a token, over all its liens. `RULE` keeps the holder's balance at or above
   *         this
   * @param _token The token
   * @param _pledgor The holder
   * @return _amount The amount
   */
  function pledgedOf(
    address _token,
    address _pledgor
  ) external view returns (uint256 _amount);

  /**
   * @notice What all holders have pledged of a token, over every lien open on it: the sum of `pledgedOf` over its
   *         holders
   * @param _token The token
   * @return _amount The amount
   */
  function pledgedTotal(
    address _token
  ) external view returns (uint256 _amount);
}
