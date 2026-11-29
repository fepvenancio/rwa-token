// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

/**
 * @title Reasons
 * @notice Frozen reason-code table (ERC-1594 style). Hooks and rules return these codes, and token rejections carry
 *         them in `IERC8473.ERC8473PolicyRejected`
 * @dev Append only: never rename, reorder or change a value. Each value is the keccak256 of its name, so `TRANSFER_OK`
 *      is non-zero and a hook or rule that forgets to set its return value rejects instead of approving. The owner
 *      reopened the table once, on 2026-11-13 and before any deployment, to take the names ERC-8473 recommends:
 *      `SENDER_NOT_ELIGIBLE`, `LOCKED_UP`, `WINDOW_CLOSED` and `KIND_NOT_ALLOWED`
 */
// public reason codes, read as `Reasons.X`; `internal` only so they inline
// solhint-disable private-vars-leading-underscore
library Reasons {
  /// @notice The movement is allowed
  bytes32 internal constant TRANSFER_OK = keccak256('TRANSFER_OK');
  /// @notice The token is paused and the movement is not a forced transfer
  bytes32 internal constant PAUSED = keccak256('PAUSED');
  /// @notice The sender's unfrozen balance is lower than the amount; a DvP pre-flight also says this of a plain cash shortfall
  bytes32 internal constant INSUFFICIENT_UNFROZEN = keccak256('INSUFFICIENT_UNFROZEN');
  /// @notice The sender is not verified in the credential registry
  bytes32 internal constant SENDER_NOT_ELIGIBLE = keccak256('SENDER_NOT_ELIGIBLE');
  /// @notice The receiver is not verified in the credential registry
  bytes32 internal constant RECEIVER_NOT_VERIFIED = keccak256('RECEIVER_NOT_VERIFIED');
  /// @notice The movement happens outside the configured settlement window
  bytes32 internal constant WINDOW_CLOSED = keccak256('WINDOW_CLOSED');
  /// @notice The movement would exceed the maximum number of holders
  bytes32 internal constant MAX_HOLDERS = keccak256('MAX_HOLDERS');
  /// @notice The sender's tokens are still locked up
  bytes32 internal constant LOCKED_UP = keccak256('LOCKED_UP');
  /// @notice The transfer intent's deadline has passed
  bytes32 internal constant INTENT_EXPIRED = keccak256('INTENT_EXPIRED');
  /// @notice The transfer intent's nonce was already used or cancelled
  bytes32 internal constant NONCE_USED = keccak256('NONCE_USED');
  /// @notice The transfer intent's signature does not match its `from`
  bytes32 internal constant BAD_SIGNATURE = keccak256('BAD_SIGNATURE');
  /// @notice The token has no policy hook installed
  bytes32 internal constant NO_HOOK = keccak256('NO_HOOK');
  /// @notice The policy hook has an empty rule set; an unconfigured hook rejects everything
  bytes32 internal constant NO_RULES = keccak256('NO_RULES');
  /// @notice The token is not a registered class of the fund, or the fund rule in its hook is not the fund's installed
  ///         rule; every movement is rejected
  bytes32 internal constant NOT_FUND_CLASS = keccak256('NOT_FUND_CLASS');
  /// @notice The transfer intent names an executor and the caller is another account
  bytes32 internal constant WRONG_EXECUTOR = keccak256('WRONG_EXECUTOR');
  /// @notice The transfer intent's `validAfter` has not been reached
  bytes32 internal constant INTENT_NOT_YET_VALID = keccak256('INTENT_NOT_YET_VALID');
  /// @notice The transfer intent states a consideration but names no executor, so nothing could enforce it
  bytes32 internal constant CONSIDERATION_NEEDS_EXECUTOR = keccak256('CONSIDERATION_NEEDS_EXECUTOR');
  /// @notice The two legs of a DvP trade do not describe the same trade: parties, amounts, tokens or nonce disagree
  bytes32 internal constant LEGS_DO_NOT_MATCH = keccak256('LEGS_DO_NOT_MATCH');
  /// @notice The movement would leave an account holding a balance above zero and below the token's minimum position
  bytes32 internal constant BELOW_MIN_POSITION = keccak256('BELOW_MIN_POSITION');
  /// @notice The sender is frozen on this token
  bytes32 internal constant SENDER_FROZEN = keccak256('SENDER_FROZEN');
  /// @notice The receiver is frozen on this token
  bytes32 internal constant RECEIVER_FROZEN = keccak256('RECEIVER_FROZEN');
  /// @notice The receiver's credential has lapsed: it can still send, burn and redeem, but not receive
  bytes32 internal constant CREDENTIAL_EXPIRED = keccak256('CREDENTIAL_EXPIRED');
  /// @notice The receiver holds an active credential that the token's policy does not accept, or the token has no policy
  bytes32 internal constant RECEIVER_NOT_ELIGIBLE = keccak256('RECEIVER_NOT_ELIGIBLE');
  /// @notice The account named to execute an intent does not hold EXECUTOR_ROLE on this token
  bytes32 internal constant NOT_EXECUTOR = keccak256('NOT_EXECUTOR');
  /// @notice The intent pays the zero address
  bytes32 internal constant ZERO_RECEIVER = keccak256('ZERO_RECEIVER');
  /// @notice A mint would take the supply above the token's cap
  bytes32 internal constant ABOVE_SUPPLY_CAP = keccak256('ABOVE_SUPPLY_CAP');
  /// @notice The token's movements between holders must be signed intents, and this one is a plain transfer
  bytes32 internal constant KIND_NOT_ALLOWED = keccak256('KIND_NOT_ALLOWED');
  /// @notice An ERC-721 movement names a sender that does not own the token; for a mint, the token already exists
  bytes32 internal constant NOT_TOKEN_OWNER = keccak256('NOT_TOKEN_OWNER');
  /// @notice The policy could not be asked: its call reverted, ran out of gas, answered fewer than 32 bytes, or the
  ///         policy has no code
  bytes32 internal constant CHECK_UNAVAILABLE = keccak256('CHECK_UNAVAILABLE');
  /// @notice The movement would leave the sender with less than it has pledged under liens
  bytes32 internal constant ENCUMBERED = keccak256('ENCUMBERED');
}
// solhint-enable private-vars-leading-underscore
