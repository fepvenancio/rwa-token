// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC7943Fungible} from 'interfaces/IERC7943Fungible.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IEncumbranceRule} from 'interfaces/IEncumbranceRule.sol';
import {ILienAgent} from 'interfaces/ILienAgent.sol';

import {EncumbranceRule} from 'contracts/hooks/rules/EncumbranceRule.sol';
import {Helpers} from 'test/mocks/Helpers.sol';

/// @notice The rule alone, against a mocked lien agent: `check` reads the sender's pledged total and the balance in `data`
abstract contract EncumbranceRuleUnitTest is Helpers {
  uint256 internal constant _BALANCE = 1000;
  uint256 internal constant _PLEDGED = 400;

  EncumbranceRule internal _rule;
  address internal _agent;
  address internal _token;
  address internal _from = makeAddr('from');
  address internal _to = makeAddr('to');
  address internal _operator = makeAddr('operator');

  function setUp() public virtual {
    _agent = _mockContract('agent');
    _token = _mockContract('token');
    // The rule belongs to whoever creates it.
    vm.prank(_agent);
    _rule = new EncumbranceRule();
    _pledged(_from, _PLEDGED);
    _pledged(_to, 0);
    _frozen(_from, 0);
  }

  function _frozen(
    address _holder,
    uint256 _amount
  ) internal {
    vm.mockCall(_token, abi.encodeCall(IERC7943Fungible.getFrozenTokens, (_holder)), abi.encode(_amount));
  }

  function _pledged(
    address _holder,
    uint256 _amount
  ) internal {
    vm.mockCall(_agent, abi.encodeCall(ILienAgent.pledgedOf, (_token, _holder)), abi.encode(_amount));
  }

  function _ctx(
    IERC8473Policy.TransferKind _kind,
    address _sender,
    address _receiver,
    uint256 _amount,
    uint256 _fromBalance
  ) internal view returns (IERC8473Policy.TransferContext memory _context) {
    _context = IERC8473Policy.TransferContext({
      token: _token,
      from: _sender,
      to: _receiver,
      tokenId: 0,
      amount: _amount,
      operator: _operator,
      kind: _kind,
      data: abi.encode(_fromBalance, uint256(7))
    });
  }

  function _transfer(
    uint256 _amount
  ) internal view returns (bytes32 _reason) {
    _reason = _rule.check(_ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _to, _amount, _BALANCE));
  }

  function _kindAt(
    uint8 _seed
  ) internal pure returns (IERC8473Policy.TransferKind _kind) {
    _kind = IERC8473Policy.TransferKind(bound(_seed, 0, 4));
  }
}

contract EncumbranceRuleUnit_Identity is EncumbranceRuleUnitTest {
  function test_ItBelongsToItsCreator() external view {
    assertEq(_rule.AGENT(), _agent);
  }

  function test_ItAnswersForItsInterfaces() external view {
    assertTrue(_rule.supportsInterface(type(IEncumbranceRule).interfaceId));
    assertTrue(_rule.supportsInterface(type(IComplianceRule).interfaceId));
    assertFalse(_rule.supportsInterface(0xdeadbeef));
    assertEq(_rule.ruleId(), keccak256('EncumbranceRule.v1'));
    assertFalse(_rule.wantsAfter());
  }

  function test_ItHasNoAccountLevelOpinion() external {
    vm.expectCall(_agent, abi.encodeWithSelector(ILienAgent.pledgedOf.selector), 0);
    assertEq(_rule.checkSend(_token, _from), Reasons.TRANSFER_OK);
    assertEq(_rule.checkReceive(_token, _from), Reasons.TRANSFER_OK);
  }
}

contract EncumbranceRuleUnit_Check is EncumbranceRuleUnitTest {
  function test_WhatIsNotPledgedMoves() external {
    vm.expectCall(_agent, abi.encodeCall(ILienAgent.pledgedOf, (_token, _from)));
    assertEq(_transfer(_BALANCE - _PLEDGED), Reasons.TRANSFER_OK);
    assertEq(_transfer(1), Reasons.TRANSFER_OK);
    assertEq(_transfer(0), Reasons.TRANSFER_OK);
  }

  function test_OneUnitOfWhatIsPledgedIsRefused() external view {
    assertEq(_transfer(_BALANCE - _PLEDGED + 1), Reasons.ENCUMBERED);
    assertEq(_transfer(_BALANCE), Reasons.ENCUMBERED);
  }

  function test_AnAmountAboveTheBalanceIsRefusedAndNothingReverts() external view {
    assertEq(_transfer(_BALANCE + 1), Reasons.ENCUMBERED);
    assertEq(_transfer(type(uint256).max), Reasons.ENCUMBERED);
  }

  function test_AHolderWithNoLienIsNotJudgedEvenAboveItsBalance() external {
    _pledged(_from, 0);
    assertEq(_transfer(_BALANCE), Reasons.TRANSFER_OK);
    // The balance is the token's to check, not the rule's.
    assertEq(_transfer(type(uint256).max), Reasons.TRANSFER_OK);
  }

  function test_TheReceiversLiensDoNotMatter() external {
    _pledged(_to, type(uint256).max);
    vm.expectCall(_agent, abi.encodeCall(ILienAgent.pledgedOf, (_token, _to)), 0);
    assertEq(_transfer(_BALANCE - _PLEDGED), Reasons.TRANSFER_OK);
  }

  function test_EveryKindWithASenderIsJudgedForcedIncluded() external view {
    for (uint8 _i = 0; _i < 5; ++_i) {
      IERC8473Policy.TransferKind _kind = IERC8473Policy.TransferKind(_i);
      if (_kind == IERC8473Policy.TransferKind.MINT) continue;
      address _receiver = _kind == IERC8473Policy.TransferKind.BURN ? address(0) : _to;
      assertEq(
        _rule.check(_ctx(_kind, _from, _receiver, _BALANCE - _PLEDGED + 1, _BALANCE)), Reasons.ENCUMBERED, 'refused'
      );
      assertEq(_rule.check(_ctx(_kind, _from, _receiver, _BALANCE - _PLEDGED, _BALANCE)), Reasons.TRANSFER_OK, 'passes');
    }
  }

  function test_AnEnforcementBurnOfPledgedTokensIsRefused() external view {
    assertEq(
      _rule.check(_ctx(IERC8473Policy.TransferKind.FORCED, _from, address(0), _BALANCE, _BALANCE)), Reasons.ENCUMBERED
    );
  }

  function test_TheDecisionDoesNotDependOnTheOperator() external view {
    IERC8473Policy.TransferContext memory _context =
      _ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _to, _BALANCE - _PLEDGED + 1, _BALANCE);
    address[3] memory _operators = [_from, _agent, _to];
    for (uint256 _i; _i < _operators.length; ++_i) {
      _context.operator = _operators[_i];
      assertEq(_rule.check(_context), Reasons.ENCUMBERED);
    }
  }

  function test_AMintHasNoSenderAndAsksNothing() external {
    vm.expectCall(_agent, abi.encodeWithSelector(ILienAgent.pledgedOf.selector), 0);
    assertEq(
      _rule.check(_ctx(IERC8473Policy.TransferKind.MINT, address(0), _from, type(uint256).max, 0)), Reasons.TRANSFER_OK
    );
    // An enforcement mint arrives as FORCED with no sender.
    assertEq(_rule.check(_ctx(IERC8473Policy.TransferKind.FORCED, address(0), _from, 1, 0)), Reasons.TRANSFER_OK);
  }

  function test_AMoveToOneselfChangesNoBalanceAndAsksNothing() external {
    vm.expectCall(_agent, abi.encodeWithSelector(ILienAgent.pledgedOf.selector), 0);
    assertEq(
      _rule.check(_ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _from, _BALANCE, _BALANCE)), Reasons.TRANSFER_OK
    );
  }

  function test_AnExecutedIntentsLongerDataIsRead() external view {
    IERC8473Policy.TransferContext memory _context =
      _ctx(IERC8473Policy.TransferKind.EXECUTED, _from, _to, _BALANCE - _PLEDGED + 1, _BALANCE);
    _context.data = abi.encode(_BALANCE, uint256(7), bytes32('ref'), uint256(99));
    assertEq(_rule.check(_context), Reasons.ENCUMBERED);
    _context.amount = _BALANCE - _PLEDGED;
    assertEq(_rule.check(_context), Reasons.TRANSFER_OK);
  }

  function test_ABalanceAlreadyBelowThePledgedTotalMovesNothing() external view {
    // Only possible after a time in which the token did not list the rule.
    assertEq(_rule.check(_ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _to, 1, _PLEDGED - 1)), Reasons.ENCUMBERED);
    // A move of nothing is not judged, so a probe of nothing passes, as for every other rule.
    assertEq(_rule.check(_ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _to, 0, _PLEDGED - 1)), Reasons.TRANSFER_OK);
  }

  function test_AnotherTokensLiensDoNotMatter() external {
    address _other = _mockContract('other');
    vm.mockCall(_agent, abi.encodeCall(ILienAgent.pledgedOf, (_other, _from)), abi.encode(0));
    IERC8473Policy.TransferContext memory _context =
      _ctx(IERC8473Policy.TransferKind.TRANSFER, _from, _to, _BALANCE, _BALANCE);
    _context.token = _other;
    vm.expectCall(_agent, abi.encodeCall(ILienAgent.pledgedOf, (_other, _from)));
    assertEq(_rule.check(_context), Reasons.TRANSFER_OK);
  }

  /// @dev For every kind but FORCED the frozen amount adds to the pledged total, so the two never overlap
  function test_AFrozenAmountAddsToThePledgedTotal() external {
    _frozen(_from, 100);
    assertEq(_transfer(_BALANCE - _PLEDGED - 100), Reasons.TRANSFER_OK);
    assertEq(_transfer(_BALANCE - _PLEDGED - 100 + 1), Reasons.ENCUMBERED);
    // An enforcement move is held to the same bound, so it cannot slide a freeze onto pledged tokens.
    assertEq(
      _rule.check(_ctx(IERC8473Policy.TransferKind.FORCED, _from, _to, _BALANCE - _PLEDGED - 100 + 1, _BALANCE)),
      Reasons.ENCUMBERED
    );
    assertEq(
      _rule.check(
        _ctx(IERC8473Policy.TransferKind.FORCED, address(_from), address(0), _BALANCE - _PLEDGED - 100, _BALANCE)
      ),
      Reasons.TRANSFER_OK
    );
  }

  function test_AFrozenAmountAsLargeAsCanBeIsRefusedAndNothingReverts() external {
    _frozen(_from, type(uint256).max);
    assertEq(_transfer(1), Reasons.ENCUMBERED);
    assertEq(_transfer(0), Reasons.TRANSFER_OK, 'a move of nothing is not judged');
  }

  function test_AHolderWithNoLienIsNotAskedForItsFrozenAmount() external {
    _pledged(_from, 0);
    vm.expectCall(_token, abi.encodeWithSelector(IERC7943Fungible.getFrozenTokens.selector), 0);
    assertEq(_transfer(_BALANCE), Reasons.TRANSFER_OK);
  }

  function testFuzz_TheSenderKeepsAtLeastWhatItPledged(
    uint8 _kindSeed,
    uint256 _balance,
    uint256 _pledgedAmount,
    uint256 _amount,
    uint256 _frozenAmount
  ) external {
    IERC8473Policy.TransferKind _kind = _kindAt(_kindSeed);
    if (_kind == IERC8473Policy.TransferKind.MINT) _kind = IERC8473Policy.TransferKind.TRANSFER;
    _pledged(_from, _pledgedAmount);
    _frozen(_from, _frozenAmount);
    bool _over = _frozenAmount > type(uint256).max - _pledgedAmount;
    bool _passes = _amount == 0 || _pledgedAmount == 0
      || (!_over && _amount <= _balance && _balance - _amount >= _pledgedAmount + _frozenAmount);
    assertEq(
      _rule.check(_ctx(_kind, _from, _to, _amount, _balance)), _passes ? Reasons.TRANSFER_OK : Reasons.ENCUMBERED
    );
  }

  function test_CheckIsAView() external {
    vm.record();
    _transfer(1);
    _transfer(_BALANCE);
    (, bytes32[] memory _writes) = vm.accesses(address(_rule));
    assertEq(_writes.length, 0);
  }
}
