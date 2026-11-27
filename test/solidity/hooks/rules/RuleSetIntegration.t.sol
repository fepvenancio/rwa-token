// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IERC20Errors} from '@openzeppelin/contracts/interfaces/draft-IERC6093.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IPolicyRegistry} from 'interfaces/IPolicyRegistry.sol';
import {ISettlementWindowRule} from 'interfaces/ISettlementWindowRule.sol';
import {ITransferIntent} from 'interfaces/ITransferIntent.sol';

import {ComplianceHook} from 'contracts/hooks/ComplianceHook.sol';
import {HolderRestrictionRule} from 'contracts/hooks/rules/HolderRestrictionRule.sol';
import {MinPositionRule} from 'contracts/hooks/rules/MinPositionRule.sol';
import {SettlementWindowRule} from 'contracts/hooks/rules/SettlementWindowRule.sol';
import {IntentTokenIntegrationTest} from 'test/solidity/tokens/IntentToken.t.sol';

/**
 * @notice Brief §6 step 5: every Phase 4 rule registered in a real ComplianceHook, in the recommended order
 *         Identity → MinPosition → HolderRestriction → SettlementWindow, with pre-flight parity against the state-changing
 *         calls. The holder cap is the fund's, tested with a fund in `FundIntegration.t.sol`
 */
contract RuleSetIntegrationTest is IntentTokenIntegrationTest {
  uint256 internal constant _MONDAY_10AM = 1_791_763_200 + 10 hours; // Mon 2026-10-12 10:00 UTC
  uint256 internal constant _SATURDAY_10AM = 1_791_763_200 + 5 days + 10 hours;

  MinPositionRule internal _minPositionRule;
  HolderRestrictionRule internal _restrictionRule;
  SettlementWindowRule internal _windowRule;
  address internal _carol = makeAddr('carol');
  address internal _dave = makeAddr('dave');

  function setUp() public virtual override {
    super.setUp(); // alice holds 1000 ether under an identity-only hook
    vm.warp(_MONDAY_10AM);
    _identity.set(_carol, true);
    _identity.set(_dave, true);

    _minPositionRule = new MinPositionRule();
    _restrictionRule = new HolderRestrictionRule();
    _windowRule = new SettlementWindowRule();
    vm.startPrank(_attester);
    _registry.attest(address(_minPositionRule).codehash, IPolicyRegistry.AttestKind.RULE, 'ipfs://min-position');
    _registry.attest(address(_restrictionRule).codehash, IPolicyRegistry.AttestKind.RULE, 'ipfs://restriction');
    _registry.attest(address(_windowRule).codehash, IPolicyRegistry.AttestKind.RULE, 'ipfs://window');
    vm.stopPrank();

    vm.startPrank(_admin);
    _windowRule.setWindow(address(_token), 9 hours, 17 hours, _windowRule.MON_TO_FRI());

    IComplianceRule[] memory _ruleSet = new IComplianceRule[](4);
    _ruleSet[0] = _identityRule;
    _ruleSet[1] = _minPositionRule;
    _ruleSet[2] = _restrictionRule;
    _ruleSet[3] = _windowRule;
    // The shared hook is already installed; the token's admin replaces the token's rule set on it.
    _hook.setRules(address(_token), _ruleSet);
    vm.stopPrank();
  }

  function _assertTransferParity(
    address _from,
    address _to,
    uint256 _amount,
    bytes32 _expected
  ) internal {
    (bool _ok, bytes32 _reason) = _token.canTransferWithReason(_from, _to, _amount);
    assertEq(_reason, _expected, 'canTransfer reason');
    assertEq(_ok, _expected == Reasons.TRANSFER_OK);
    if (_expected != Reasons.TRANSFER_OK) vm.expectRevert(_rejected(_expected));
    vm.prank(_from);
    _token.transfer(_to, _amount);
  }

  function _assertExecuteParity(
    ITransferIntent.TransferIntent memory _i,
    bytes memory _sig,
    bytes32 _expected
  ) internal {
    (bool _ok, bytes32 _reason) = _token.canExecute(_i, _sig, _executor);
    assertEq(_reason, _expected, 'canExecute reason');
    assertEq(_ok, _expected == Reasons.TRANSFER_OK);
    if (_expected != Reasons.TRANSFER_OK) vm.expectRevert(_rejected(_expected));
    vm.prank(_executor);
    _token.executeTransfer(_i, _sig);
  }
}

contract RuleSetIntegration_Lockup is RuleSetIntegrationTest {
  function test_WhenAHolderIsLocked_TransfersAndIntentsAgreeUntilUnlock() external {
    vm.prank(_agent);
    _restrictionRule.setLockup(address(_token), _alice, block.timestamp + 30 days);

    // The standard's account question agrees: a locked holder cannot send, and can still be paid.
    assertFalse(_token.canSend(_alice));
    assertTrue(_token.canReceive(_alice));
    _assertTransferParity(_alice, _bob, 1 ether, Reasons.LOCKED_UP);
    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1 ether, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.LOCKED_UP);

    vm.prank(_agent);
    _token.forcedTransfer(_alice, _bob, 1 ether); // FORCED is exempt
    assertEq(_token.balanceOf(_bob), 1 ether);

    vm.warp(block.timestamp + 30 days); // the unlock second; plain transfers ignore the settlement window
    assertTrue(_token.canSend(_alice));
    _assertTransferParity(_alice, _bob, 1 ether, Reasons.TRANSFER_OK);
  }
}

contract RuleSetIntegration_SettlementWindow is RuleSetIntegrationTest {
  function test_WhenOutsideTheWindow_IntentsAreRejectedButPlainTransfersAreNot() external {
    vm.warp(_SATURDAY_10AM);
    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1 ether, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.WINDOW_CLOSED);
    _assertTransferParity(_alice, _bob, 1 ether, Reasons.TRANSFER_OK);
  }

  function test_WhenInsideTheWindow_IntentsSettle() external {
    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1 ether, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.TRANSFER_OK);
    assertEq(_token.balanceOf(_bob), 1 ether);
  }

  /// @dev A window can be changed but never cleared (`setWindow` refuses an empty day mask), so the way to stop
  ///      windowing a token is to take the rule out of its list
  function test_WhenTheWindowRuleIsTakenOutOfTheList_IntentsSettleOutsideTheWindow() external {
    vm.warp(_SATURDAY_10AM);
    vm.expectRevert(ISettlementWindowRule.SettlementWindowRule_InvalidWindow.selector);
    vm.prank(_admin);
    _windowRule.setWindow(address(_token), 9 hours, 17 hours, 0);

    IComplianceRule[] memory _withoutWindow = new IComplianceRule[](3);
    _withoutWindow[0] = _identityRule;
    _withoutWindow[1] = _minPositionRule;
    _withoutWindow[2] = _restrictionRule;
    vm.prank(_admin);
    _hook.setRules(address(_token), _withoutWindow);

    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1 ether, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.TRANSFER_OK);
    assertEq(_token.balanceOf(_bob), 1 ether);
  }
}

contract RuleSetIntegration_AccountQuestions is RuleSetIntegrationTest {
  /// @dev ERC-7943 has `canTransfer` perform a `canSend` check on the sender and a `canReceive` check on the receiver.
  ///      For a plain transfer here it is not true while either is false, whatever the freeze, the lockup or the identity
  ///      says (one way only: the enforcement kinds are not driven)
  function testFuzz_CanTransferNeverExceedsTheAccountQuestions(
    bool _bobSends,
    bool _freezeSender,
    bool _lockSender,
    bool _freezeReceiver,
    bool _unverifiedReceiver,
    bool _wholeBalance
  ) external {
    address _sender = _bobSends ? _bob : _alice;
    address _receiver = _unverifiedReceiver ? _eve : _carol;
    vm.startPrank(_agent);
    if (_freezeSender) _restrictionRule.setFrozen(address(_token), _sender, true);
    if (_lockSender) _restrictionRule.setLockup(address(_token), _sender, block.timestamp + 1 days);
    if (_freezeReceiver) _restrictionRule.setFrozen(address(_token), _receiver, true);
    vm.stopPrank();

    uint256 _balance = _token.balanceOf(_sender);
    uint256 _amount = _wholeBalance && _balance > 0 ? _balance : (_balance > 1 ? 1 : 0);
    if (_token.canTransfer(_sender, _receiver, _amount)) {
      assertTrue(_token.canSend(_sender), 'canTransfer without canSend');
      assertTrue(_token.canReceive(_receiver), 'canTransfer without canReceive');
    }
  }
}

/// @dev ERC-8473, policy requirement 4: for every kind except FORCED the policy does not permit a movement when its
///      own account check rejects the sender or the receiver. Asked of the hook directly, as anyone may
contract RuleSetIntegration_PolicyRequirement4 is RuleSetIntegrationTest {
  function testFuzz_ThePolicyNeverPermitsWhatAnAccountCheckRejects(
    uint256 _kindSeed,
    uint256 _senderSeed,
    uint256 _receiverSeed,
    bool _freezeSender,
    bool _lockSender,
    bool _freezeReceiver,
    bool _wholeBalance,
    address _operator
  ) external {
    IERC8473Policy.TransferKind[4] memory _kinds = [
      IERC8473Policy.TransferKind.TRANSFER,
      IERC8473Policy.TransferKind.EXECUTED,
      IERC8473Policy.TransferKind.MINT,
      IERC8473Policy.TransferKind.BURN
    ];
    IERC8473Policy.TransferKind _kind = _kinds[bound(_kindSeed, 0, 3)];
    // alice holds tokens, bob is verified and empty, eve is not verified
    address _sender = [_alice, _bob, _eve][bound(_senderSeed, 0, 2)];
    address _receiver = [_carol, _bob, _eve][bound(_receiverSeed, 0, 2)];
    vm.startPrank(_agent);
    if (_freezeSender) _restrictionRule.setFrozen(address(_token), _sender, true);
    if (_lockSender) _restrictionRule.setLockup(address(_token), _sender, block.timestamp + 1 days);
    if (_freezeReceiver) _restrictionRule.setFrozen(address(_token), _receiver, true);
    vm.stopPrank();

    address _from = _kind == IERC8473Policy.TransferKind.MINT ? address(0) : _sender;
    address _to = _kind == IERC8473Policy.TransferKind.BURN ? address(0) : _receiver;
    uint256 _fromBalance = _from == address(0) ? 0 : _token.balanceOf(_from);
    uint256 _toBalance = _to == address(0) ? 0 : _token.balanceOf(_to);
    IERC8473Policy.TransferContext memory _context = IERC8473Policy.TransferContext({
      token: address(_token),
      from: _from,
      to: _to,
      tokenId: 0,
      amount: _wholeBalance && _fromBalance > 0 ? _fromBalance : 1,
      operator: _operator,
      kind: _kind,
      data: _kind == IERC8473Policy.TransferKind.EXECUTED
        ? abi.encode(_fromBalance, _toBalance, keccak256('ref'), block.timestamp)
        : abi.encode(_fromBalance, _toBalance)
    });

    if (_hook.checkTransfer(_context) != Reasons.TRANSFER_OK) return;
    if (_from != address(0)) {
      assertEq(_hook.checkSend(address(_token), _from), Reasons.TRANSFER_OK, 'permitted, but checkSend rejects');
    }
    if (_to != address(0)) {
      assertEq(_hook.checkReceive(address(_token), _to), Reasons.TRANSFER_OK, 'permitted, but checkReceive rejects');
    }
  }
}

contract RuleSetIntegration_Freeze is RuleSetIntegrationTest {
  function _freeze(
    address _account,
    bool _frozen
  ) internal {
    vm.prank(_agent);
    _restrictionRule.setFrozen(address(_token), _account, _frozen);
  }

  function test_WhenTheSenderIsFrozen_TransfersAndIntentsAgreeUntilUnfrozen() external {
    _freeze(_alice, true);

    _assertTransferParity(_alice, _bob, 1 ether, Reasons.SENDER_FROZEN);
    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1 ether, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.SENDER_FROZEN);
    assertFalse(_token.canSend(_alice));
    assertFalse(_token.canReceive(_alice));

    _freeze(_alice, false);
    assertTrue(_token.canSend(_alice));
    _assertTransferParity(_alice, _bob, 1 ether, Reasons.TRANSFER_OK);
  }

  /// @dev RD4: the freeze on the receiver applies to a mint and to a forced transfer as well
  function test_WhenTheReceiverIsFrozen_TransfersMintsAndForcedMovesAreRejected() external {
    _freeze(_bob, true);

    _assertTransferParity(_alice, _bob, 1 ether, Reasons.RECEIVER_FROZEN);
    vm.expectRevert(_rejected(Reasons.RECEIVER_FROZEN));
    vm.prank(_minter);
    _token.mint(_bob, 1 ether);
    vm.expectRevert(_rejected(Reasons.RECEIVER_FROZEN));
    vm.prank(_agent);
    _token.forcedTransfer(_alice, _bob, 1 ether);
    assertFalse(_token.canReceive(_bob));
    assertFalse(_token.canSend(_bob));
  }

  /// @dev A frozen holder can still be moved out of by force, and that is the enforcement route
  function test_WhenTheSenderIsFrozen_AForcedTransferToAQuarantineAccountWorks() external {
    _freeze(_alice, true);
    vm.prank(_agent);
    _token.forcedTransfer(_alice, _treasury, 1 ether);
    assertEq(_token.balanceOf(_treasury), 1 ether);
  }

  /// @dev Owner decision of 2026-11-13, replacing RD4: the burner's burn is enforcement, announced as FORCED, so it
  ///      takes tokens from a frozen account as a forced transfer does. A holder's own burn stays refused
  function test_WhenTheSenderIsFrozen_TheEnforcementBurnPasses() external {
    _freeze(_alice, true);
    vm.prank(_burner);
    _token.burn(_alice, 1 ether);
    assertEq(_token.balanceOf(_alice), 999 ether);
    assertFalse(_token.canTransfer(_alice, address(0), 1 ether));
  }

  function test_WhenAFrozenHolderIsAlsoLocked_TheFreezeIsReportedFirst() external {
    _freeze(_alice, true);
    vm.prank(_agent);
    _restrictionRule.setLockup(address(_token), _alice, block.timestamp + 30 days);
    _assertTransferParity(_alice, _bob, 1 ether, Reasons.SENDER_FROZEN);
  }
}

/// @notice L-1: dust can no longer be used to take holder slots or to leave a position nobody can exit
contract RuleSetIntegration_MinPosition is RuleSetIntegrationTest {
  uint256 internal constant _MIN = 10 ether;

  function setUp() public override {
    super.setUp();
    vm.prank(_admin);
    _minPositionRule.setMinPosition(address(_token), _MIN);
  }

  function test_WhenADustTransferTargetsAnEmptyAccount_ItIsRejectedWithParity() external {
    _assertTransferParity(_alice, _bob, 1, Reasons.BELOW_MIN_POSITION);
    (ITransferIntent.TransferIntent memory _i, bytes memory _sig) = _signedIntent(_bob, 1, keccak256('n'));
    _assertExecuteParity(_i, _sig, Reasons.BELOW_MIN_POSITION);
    assertEq(_token.balanceOf(_bob), 0);

    _assertTransferParity(_alice, _bob, _MIN, Reasons.TRANSFER_OK);
    assertEq(_token.balanceOf(_bob), _MIN);
  }

  function test_WhenATransferWouldLeaveDustBehind_ItIsRejected() external {
    _assertTransferParity(_alice, _bob, 1000 ether - 1, Reasons.BELOW_MIN_POSITION);
    _assertTransferParity(_alice, _bob, 1000 ether, Reasons.TRANSFER_OK);
    assertEq(_token.balanceOf(_alice), 0);
  }

  function test_WhenAMintWouldLeaveDust_ItIsRejected() external {
    vm.expectRevert(_rejected(Reasons.BELOW_MIN_POSITION));
    vm.prank(_minter);
    _token.mint(_bob, _MIN - 1);
    vm.prank(_minter);
    _token.mint(_bob, _MIN);
    assertEq(_token.balanceOf(_bob), _MIN);
  }

  /// @dev Enforcement is exempt: a forced transfer may leave or create a dust position
  function test_WhenForced_DustIsAllowed() external {
    vm.prank(_agent);
    _token.forcedTransfer(_alice, _dave, 1);
    assertEq(_token.balanceOf(_dave), 1);
  }

  function test_WhenAnEnforcementBurnLeavesDust_ItIsAllowed() external {
    vm.prank(_burner);
    _token.burn(_alice, 1000 ether - 1);
    assertEq(_token.balanceOf(_alice), 1);
  }

  /// @dev A minimum of zero switches the rule off for the token
  function test_WhenTheMinimumIsSwitchedOff_DustMovesAgain() external {
    vm.prank(_admin);
    _minPositionRule.setMinPosition(address(_token), 0);
    _assertTransferParity(_alice, _bob, 1, Reasons.TRANSFER_OK);
  }

  /// @dev The account answers have no opinion about an amount: a would-be holder can still receive
  function test_WhenAMinimumIsSet_CanReceiveStillAcceptsAnEmptyVerifiedAccount() external view {
    assertTrue(_token.canReceive(_bob));
    assertTrue(_token.canSend(_alice));
  }
}

/// @notice ERC-7943 leaves a balance shortfall to the base standard: `canTransfer` does not return false for it, the
///         write reverts with the base error, and the reasoned pre-flight keeps the truth. The real rules must tolerate
///         an amount above the balance for that to hold
contract RuleSetIntegration_BalanceShortfall is RuleSetIntegrationTest {
  function test_WhenTheAmountExceedsTheBalance_ThePlainAnswerIsTrueAndTheWriteRevertsWithTheBaseError() external {
    uint256 _balance = _token.balanceOf(_alice);
    assertTrue(_token.canTransfer(_alice, _bob, _balance + 1));
    (bool _ok, bytes32 _reason) = _token.canTransferWithReason(_alice, _bob, _balance + 1);
    assertFalse(_ok);
    assertEq(_reason, Reasons.INSUFFICIENT_UNFROZEN);
    vm.expectRevert(
      abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, _alice, _balance, _balance + 1)
    );
    vm.prank(_alice);
    _token.transfer(_bob, _balance + 1);
  }

  /// @dev The permissioned rules still decide: an unverified receiver or a lockup make the plain answer false
  ///      whatever the amount
  function test_WhenTheAmountExceedsTheBalanceAndARuleRejects_ThePlainAnswerIsFalse() external {
    assertFalse(_token.canTransfer(_alice, _eve, 5000 ether)); // unverified receiver
    vm.prank(_agent);
    _restrictionRule.setLockup(address(_token), _alice, block.timestamp + 1 days);
    assertFalse(_token.canTransfer(_alice, _bob, 5000 ether)); // locked sender
  }

  /// @dev The plain answer must not revert, as ERC-7943 requires, for any amount and with a minimum set, which the
  ///      rules of this list do by never subtracting an amount from a balance that it does not fit in. Above the
  ///      balance it is true unless a rule objects to the receiver's new position: here, one below the minimum
  function testFuzz_WhateverTheAmount_ThePlainAnswerNeverRevertsAndAboveTheBalanceFollowsTheMinimum(
    uint256 _amount,
    uint256 _minimum
  ) external {
    _minimum = bound(_minimum, 0, 2000 ether);
    vm.prank(_admin);
    _minPositionRule.setMinPosition(address(_token), _minimum);
    bool _plain = _token.canTransfer(_alice, _bob, _amount);
    if (_amount > _token.balanceOf(_alice)) assertEq(_plain, _amount >= _minimum);
  }
}
