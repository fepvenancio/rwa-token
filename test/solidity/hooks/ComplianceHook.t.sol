// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {IERC165} from '@openzeppelin/contracts/utils/introspection/IERC165.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceHook} from 'interfaces/IComplianceHook.sol';
import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC8473} from 'interfaces/IERC8473.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IPolicyRegistry} from 'interfaces/IPolicyRegistry.sol';

import {ComplianceHook} from 'contracts/hooks/ComplianceHook.sol';
import {Helpers} from 'test/mocks/Helpers.sol';

/**
 * @notice One hook serves many tokens: the rules and the after mask are keyed by token, and a token's rules are set by
 *         that token's own DEFAULT_ADMIN_ROLE or by the token itself (so its initialiser can install them)
 */
/// @notice A rule that records, from its `onInstall`, how many rules the calling hook holds for the token at that moment
contract InstallObservingRule {
  /// @notice The rule count the hook reported during `onInstall`; the maximum until it has been called
  uint256 public seen = type(uint256).max;

  function onInstall(
    address _token,
    address
  ) external {
    seen = IComplianceHook(msg.sender).ruleCount(_token);
  }

  function ruleId() external pure returns (bytes32 _ruleId) {
    _ruleId = keccak256('InstallObservingRule');
  }

  function wantsAfter() external pure returns (bool _wantsAfter) {
    _wantsAfter = false;
  }
}

contract ComplianceHookUnitTest is Helpers {
  ComplianceHook internal _hook;
  address internal _tokenAdmin = makeAddr('tokenAdmin');
  address internal _token;
  address internal _otherToken;
  address internal _from = makeAddr('from');
  address internal _to = makeAddr('to');
  address internal _registry;

  function setUp() public virtual {
    _registry = _mockContract('registry');
    _token = _mockContract('token');
    _otherToken = _mockContract('otherToken');
    _hook = new ComplianceHook(IPolicyRegistry(_registry));
    _setAdmin(_token, _tokenAdmin, true);
    // `setRules` tells an added rule which policy the token consults now.
    vm.mockCall(_token, abi.encodeCall(IERC8473.policy, ()), abi.encode(address(_hook)));
    vm.mockCall(_otherToken, abi.encodeCall(IERC8473.policy, ()), abi.encode(address(_hook)));
  }

  /// @dev Mocks the token's own answer to `hasRole(DEFAULT_ADMIN_ROLE, account)`
  function _setAdmin(
    address _tokenAddress,
    address _account,
    bool _isAdmin
  ) internal {
    vm.mockCall(_tokenAddress, abi.encodeCall(IAccessControl.hasRole, (bytes32(0), _account)), abi.encode(_isAdmin));
  }

  /// @dev Creates a mocked, attested rule
  function _newRule(
    string memory _name,
    bool _wantsAfter
  ) internal returns (IComplianceRule _rule) {
    _rule = IComplianceRule(_mockContract(_name));
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_rule), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(true)
    );
    vm.mockCall(address(_rule), abi.encodeCall(IComplianceRule.ruleId, ()), abi.encode(keccak256(bytes(_name))));
    vm.mockCall(address(_rule), abi.encodeCall(IComplianceRule.wantsAfter, ()), abi.encode(_wantsAfter));
    vm.mockCall(address(_rule), abi.encodeWithSelector(IComplianceRule.onInstall.selector), '');
  }

  function _mockCheck(
    IComplianceRule _rule,
    bytes32 _reason
  ) internal {
    vm.mockCall(address(_rule), abi.encodeWithSelector(IComplianceRule.check.selector), abi.encode(_reason));
  }

  /// @dev Installs a rule set on `_token` as its admin
  function _install(
    IComplianceRule[] memory _ruleSet
  ) internal {
    vm.prank(_tokenAdmin);
    _hook.setRules(_token, _ruleSet);
  }

  function _none() internal pure returns (IComplianceRule[] memory _ruleSet) {
    _ruleSet = new IComplianceRule[](0);
  }

  function _one(
    IComplianceRule _rule
  ) internal pure returns (IComplianceRule[] memory _ruleSet) {
    _ruleSet = new IComplianceRule[](1);
    _ruleSet[0] = _rule;
  }

  function _two(
    IComplianceRule _a,
    IComplianceRule _b
  ) internal pure returns (IComplianceRule[] memory _ruleSet) {
    _ruleSet = new IComplianceRule[](2);
    _ruleSet[0] = _a;
    _ruleSet[1] = _b;
  }

  function _ctxFor(
    address _tokenAddress
  ) internal view returns (IERC8473Policy.TransferContext memory _context) {
    _context = IERC8473Policy.TransferContext({
      token: _tokenAddress,
      from: _from,
      to: _to,
      tokenId: 0,
      amount: 1,
      operator: _from,
      kind: IERC8473Policy.TransferKind.TRANSFER,
      data: abi.encode(uint256(0), uint256(0))
    });
  }

  function _ctx() internal view returns (IERC8473Policy.TransferContext memory _context) {
    _context = _ctxFor(_token);
  }

  /// @dev Observes a token's after mask: its `afterTransfer` must call `_rule.after_` exactly `_times` times
  function _assertAfterReaches(
    address _tokenAddress,
    IComplianceRule _rule,
    uint64 _times
  ) internal {
    vm.mockCall(address(_rule), abi.encodeWithSelector(IComplianceRule.after_.selector), '');
    vm.expectCall(address(_rule), abi.encodeWithSelector(IComplianceRule.after_.selector), _times);
    vm.prank(_tokenAddress);
    _hook.afterTransfer(_ctxFor(_tokenAddress));
  }
}

contract ComplianceHookUnit_Constructor is ComplianceHookUnitTest {
  function test_WhenRegistryIsZero_ItReverts() external {
    vm.expectRevert(IComplianceHook.ComplianceHook_ZeroAddress.selector);
    new ComplianceHook(IPolicyRegistry(address(0)));
  }

  function test_WhenValid_ItSetsTheRegistryAndStartsEmpty() external view {
    assertEq(address(_hook.REGISTRY()), _registry);
    assertEq(_hook.ruleCount(_token), 0);
    assertEq(_hook.MAX_RULES(), 16);
  }

  /// @dev The point of the shared hook: the only immutable is the registry, so one attestation serves every token
  function test_WhenTwoHooksShareARegistry_TheyShareACodehash() external {
    ComplianceHook _second = new ComplianceHook(IPolicyRegistry(_registry));
    assertEq(address(_second).codehash, address(_hook).codehash);
  }

  function test_WhenTheRegistryDiffers_ItChangesTheCodehash() external {
    ComplianceHook _other = new ComplianceHook(IPolicyRegistry(_mockContract('otherRegistry')));
    assertNotEq(address(_other).codehash, address(_hook).codehash);
  }
}

contract ComplianceHookUnit_SetRules is ComplianceHookUnitTest {
  function test_WhenCallerIsNotTheTokenAdmin_ItReverts() external {
    address _stranger = makeAddr('stranger');
    _setAdmin(_token, _stranger, false);
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotTokenAdmin.selector, _token, _stranger));
    vm.prank(_stranger);
    _hook.setRules(_token, _none());
  }

  function test_WhenTheTokenHasNoCodeAndCallerIsNotTheToken_ItReverts() external {
    address _ghost = makeAddr('ghost');
    address _stranger = makeAddr('stranger');
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotTokenAdmin.selector, _ghost, _stranger));
    vm.prank(_stranger);
    _hook.setRules(_ghost, _none());
  }

  /// @dev The initialiser of a token runs before the token has any role the hook could ask about
  function test_WhenCallerIsTheToken_ItInstallsWithoutAskingTheToken() external {
    IComplianceRule _rule = _newRule('rule', false);
    vm.expectCall(_token, abi.encodeWithSelector(IAccessControl.hasRole.selector), 0);
    vm.prank(_token);
    _hook.setRules(_token, _one(_rule));
    assertEq(_hook.ruleCount(_token), 1);
  }

  /// @dev A token can set its own rules and nobody else's
  function test_WhenCallerIsAnotherToken_ItCannotSetTheRulesOfThisOne() external {
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotTokenAdmin.selector, _token, _otherToken));
    _setAdmin(_token, _otherToken, false);
    vm.prank(_otherToken);
    _hook.setRules(_token, _none());
  }

  function test_WhenAdminOfOneTokenSetsAnother_ItReverts() external {
    _setAdmin(_otherToken, _tokenAdmin, false);
    vm.expectRevert(
      abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotTokenAdmin.selector, _otherToken, _tokenAdmin)
    );
    vm.prank(_tokenAdmin);
    _hook.setRules(_otherToken, _none());
  }

  function test_WhenAboveTheCap_ItReverts(
    uint256 _length
  ) external {
    _length = bound(_length, _hook.MAX_RULES() + 1, 64);
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_TooManyRules.selector, _length));
    vm.prank(_tokenAdmin);
    _hook.setRules(_token, new IComplianceRule[](_length));
  }

  /// @dev The cap is per token, not per hook
  function test_WhenTwoTokensEachHoldTheCap_BothAreAccepted() external {
    uint256 _length = _hook.MAX_RULES();
    IComplianceRule[] memory _ruleSet = new IComplianceRule[](_length);
    for (uint256 _i; _i < _length; ++_i) {
      _ruleSet[_i] = _newRule(string.concat('rule', vm.toString(_i)), false);
    }
    _install(_ruleSet);
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _ruleSet);
    assertEq(_hook.ruleCount(_token), 16);
    assertEq(_hook.ruleCount(_otherToken), 16);
  }

  function test_WhenARuleIsNotAttested_ItReverts() external {
    IComplianceRule _rule = _newRule('rule', false);
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_rule), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(false)
    );
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotAttested.selector, address(_rule)));
    _install(_one(_rule));
  }

  function test_WhenARuleIsDuplicated_ItReverts() external {
    IComplianceRule _rule = _newRule('rule', false);
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_DuplicateRule.selector, address(_rule)));
    _install(_two(_rule, _rule));
  }

  /// @dev Regression: two instances of the same rule type (same `ruleId`) were accepted, making
  ///      `RuleSetChanged` ambiguous for indexers. One instance of each rule type per token
  function test_WhenTwoRulesShareARuleId_ItReverts() external {
    IComplianceRule _first = _newRule('identity', false);
    IComplianceRule _second = _newRule('identity-second-instance', false);
    vm.mockCall(address(_second), abi.encodeCall(IComplianceRule.ruleId, ()), abi.encode(keccak256('identity')));
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_DuplicateRule.selector, address(_second)));
    _install(_two(_first, _second));
  }

  function test_WhenValid_ItStoresTheOrderAndEmitsWithTheToken() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', true);
    bytes32[] memory _ids = new bytes32[](2);
    _ids[0] = keccak256('a');
    _ids[1] = keccak256('b');

    vm.expectEmit(address(_hook));
    emit IComplianceHook.RuleSetChanged(_token, _ids);
    _install(_two(_a, _b));

    IComplianceRule[] memory _installed = _hook.rules(_token);
    assertEq(_installed.length, 2);
    assertEq(address(_installed[0]), address(_a));
    assertEq(address(_installed[1]), address(_b));
    _assertAfterReaches(_token, _b, 1);
  }

  /// @dev The policy is asked for before anything is stored, also when the new list adds no rule
  function test_ACallerThatCannotNameItsPolicyCannotSetItsOwnRules() external {
    address _nobody = makeAddr('nobody');
    vm.expectRevert();
    vm.prank(_nobody);
    _hook.setRules(_nobody, _none());
    assertEq(_hook.ruleCount(_nobody), 0);

    IComplianceRule _a = _newRule('a', false);
    _install(_two(_a, _newRule('b', false)));
    vm.mockCallRevert(_token, abi.encodeCall(IERC8473.policy, ()), 'no policy');
    vm.expectRevert('no policy');
    vm.prank(_tokenAdmin);
    _hook.setRules(_token, _one(_a));
    assertEq(_hook.ruleCount(_token), 2);
  }

  /// @dev A list of the cap, then of one, then of the cap again with other rules, then of none: at each step the hook
  ///      holds exactly the list it was given, in order, and asks no rule of an earlier list
  function test_WhenAListShrinksAndGrows_NoRuleOfAnEarlierListIsHeldOrAsked() external {
    IComplianceRule[] memory _first = _many('first', 16);
    IComplianceRule[] memory _second = _many('second', 16);
    _install(_first);
    _assertHolds(_first);

    _install(_one(_second[0]));
    _assertHolds(_one(_second[0]));
    _assertNotAsked(_first);

    _install(_second);
    _assertHolds(_second);
    _assertNotAsked(_first);

    _install(_none());
    assertEq(_hook.ruleCount(_token), 0);
    assertEq(_hook.rules(_token).length, 0);
    _assertNotAsked(_second);

    // The first place and the last, after an empty list.
    _install(_two(_first[15], _first[0]));
    _assertHolds(_two(_first[15], _first[0]));
  }

  /// @dev The rule in the last place of a full list is asked after the transfer, and the fifteen before it are not
  function test_TheLastOfSixteenRulesIsReachedAfterATransfer() external {
    IComplianceRule[] memory _list = _many('quiet', 16);
    IComplianceRule _last = _newRule('loud', true);
    _list[15] = _last;
    _install(_list);
    for (uint256 _i; _i < 15; ++_i) {
      vm.expectCall(address(_list[_i]), abi.encodeWithSelector(IComplianceRule.after_.selector), 0);
    }
    _assertAfterReaches(_token, _last, 1);
  }

  function _many(
    string memory _prefix,
    uint256 _count
  ) internal returns (IComplianceRule[] memory _list) {
    _list = new IComplianceRule[](_count);
    for (uint256 _i; _i < _count; ++_i) {
      _list[_i] = _newRule(string.concat(_prefix, vm.toString(_i)), false);
      _mockCheck(_list[_i], Reasons.TRANSFER_OK);
    }
  }

  /// @dev The hook's list is exactly `_list`, and a check asks its rules in order: each rule's refusal is the answer
  ///      when the rules before it accept, whatever the rule after it says
  function _assertHolds(
    IComplianceRule[] memory _list
  ) internal {
    IComplianceRule[] memory _held = _hook.rules(_token);
    assertEq(_held.length, _list.length, 'length');
    assertEq(_hook.ruleCount(_token), _list.length, 'count');
    assertEq(_hook.checkTransfer(_ctx()), Reasons.TRANSFER_OK);
    for (uint256 _i; _i < _list.length; ++_i) {
      assertEq(address(_held[_i]), address(_list[_i]), 'order');
      bytes32 _own = keccak256(abi.encode('refusal', _i));
      _mockCheck(_list[_i], _own);
      if (_i + 1 < _list.length) _mockCheck(_list[_i + 1], Reasons.PAUSED);
      assertEq(_hook.checkTransfer(_ctx()), _own, 'asked in order');
      _mockCheck(_list[_i], Reasons.TRANSFER_OK);
      if (_i + 1 < _list.length) _mockCheck(_list[_i + 1], Reasons.TRANSFER_OK);
    }
  }

  /// @dev A rule of `_list` that the hook no longer holds would refuse, and the check still passes: it is not asked
  function _assertNotAsked(
    IComplianceRule[] memory _list
  ) internal {
    IComplianceRule[] memory _held = _hook.rules(_token);
    for (uint256 _i; _i < _list.length; ++_i) {
      bool _stillHeld;
      for (uint256 _j; _j < _held.length; ++_j) {
        if (_held[_j] == _list[_i]) _stillHeld = true;
      }
      if (!_stillHeld) _mockCheck(_list[_i], Reasons.PAUSED);
    }
    bytes32 _expected = _held.length == 0 ? Reasons.NO_RULES : Reasons.TRANSFER_OK;
    assertEq(_hook.checkTransfer(_ctx()), _expected, 'a dropped rule was asked');
    for (uint256 _i; _i < _list.length; ++_i) {
      _mockCheck(_list[_i], Reasons.TRANSFER_OK);
    }
  }

  function test_WhenReplaced_ItDropsThePreviousSet() external {
    IComplianceRule _a = _newRule('a', true);
    _install(_two(_a, _newRule('b', false)));
    _install(_one(_newRule('c', false)));
    assertEq(_hook.ruleCount(_token), 1);
    _assertAfterReaches(_token, _a, 0);
  }

  /// @dev Rule sets are keyed by token: setting one leaves the other untouched
  function test_WhenOneTokenIsSet_AnotherTokenKeepsItsOwnRules() external {
    IComplianceRule _a = _newRule('a', true);
    IComplianceRule _b = _newRule('b', false);
    _install(_one(_a));
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _one(_b));

    assertEq(address(_hook.rules(_token)[0]), address(_a));
    assertEq(address(_hook.rules(_otherToken)[0]), address(_b));
    _assertAfterReaches(_token, _a, 1);
    _assertAfterReaches(_otherToken, _b, 0);
  }

  /// @dev Replacing one token's rules must not clear another token's after mask
  function test_WhenOneTokenIsReplaced_AnotherTokensAfterMaskIsKept() external {
    _install(_one(_newRule('a', true)));
    IComplianceRule _b = _newRule('b', true);
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _one(_b));
    _install(_none());
    _assertAfterReaches(_otherToken, _b, 1);
  }
}

contract ComplianceHookUnit_SetRulesTellsAddedRules is ComplianceHookUnitTest {
  /// @dev An added rule is told, with the policy the token consults now as the previous policy
  function test_WhenARuleIsAdded_ItIsToldWithTheTokensPolicy() external {
    IComplianceRule _a = _newRule('a', false);
    vm.expectCall(address(_a), abi.encodeCall(IComplianceRule.onInstall, (_token, address(_hook))), 1);
    _install(_one(_a));
  }

  /// @dev A hook being prepared for a token that still consults another policy names that other policy
  function test_WhenTheTokenConsultsAnotherPolicy_TheRuleIsToldThatOne() external {
    address _current = makeAddr('currentPolicy');
    vm.mockCall(_token, abi.encodeCall(IERC8473.policy, ()), abi.encode(_current));
    IComplianceRule _a = _newRule('a', false);
    vm.expectCall(address(_a), abi.encodeCall(IComplianceRule.onInstall, (_token, _current)), 1);
    _install(_one(_a));
  }

  /// @dev A rule the replaced list already held has nothing new to confirm
  function test_WhenARuleStays_ItIsNotToldAgain() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_one(_a));
    vm.expectCall(address(_a), abi.encodeWithSelector(IComplianceRule.onInstall.selector), 0);
    vm.expectCall(address(_b), abi.encodeCall(IComplianceRule.onInstall, (_token, address(_hook))), 1);
    _install(_two(_b, _a));
  }

  /// @dev A rule may ask the hook which rules it held: it must see the list that lacked it
  function test_WhenARuleIsAdded_ItIsToldBeforeTheListIsStored() external {
    IComplianceRule _a = _newRule('a', false);
    _install(_one(_a));
    InstallObservingRule _observer = new InstallObservingRule();
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_observer), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(true)
    );
    _install(_two(_a, IComplianceRule(address(_observer))));
    assertEq(_observer.seen(), 1, 'the rule saw the new list');
    assertEq(_hook.ruleCount(_token), 2);
  }

  /// @dev A rule that refuses to go live leaves the list as it was
  function test_WhenAnAddedRuleRefuses_TheOldListStays() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_one(_a));
    vm.mockCallRevert(address(_b), abi.encodeWithSelector(IComplianceRule.onInstall.selector), 'stale');
    vm.expectRevert('stale');
    _install(_two(_a, _b));
    IComplianceRule[] memory _kept = _hook.rules(_token);
    assertEq(_kept.length, 1);
    assertEq(address(_kept[0]), address(_a));
  }

  /// @dev The whole list is validated before any rule is called: here the first rule would refuse, and the error is the
  ///      second rule's missing attestation
  function test_WhenALaterRuleIsNotAttested_NoRuleIsCalled() external {
    IComplianceRule _a = _newRule('a', false);
    vm.mockCallRevert(address(_a), abi.encodeWithSelector(IComplianceRule.onInstall.selector), 'called');
    IComplianceRule _rogue = IComplianceRule(_mockContract('rogue'));
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_rogue), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(false)
    );
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotAttested.selector, address(_rogue)));
    _install(_two(_a, _rogue));
  }

  /// @dev The same for two rules of one type
  function test_WhenTwoRulesShareAnId_NoRuleIsCalled() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _twin = _newRule('twin', false);
    vm.mockCall(address(_twin), abi.encodeCall(IComplianceRule.ruleId, ()), abi.encode(keccak256('a')));
    vm.mockCallRevert(address(_a), abi.encodeWithSelector(IComplianceRule.onInstall.selector), 'called');
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_DuplicateRule.selector, address(_twin)));
    _install(_two(_a, _twin));
  }
}

contract ComplianceHookUnit_BeforeTransfer is ComplianceHookUnitTest {
  /// @dev Regression: an unconfigured hook approved every movement
  function test_WhenNoRules_ItReturnsNoRules() external view {
    assertEq(_hook.checkTransfer(_ctx()), Reasons.NO_RULES);
  }

  /// @dev A token that was never configured fails closed even when another token has rules
  function test_WhenAnotherTokenHasRules_ThisTokenStillReturnsNoRules() external {
    IComplianceRule _a = _newRule('a', false);
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _one(_a));
    _mockCheck(_a, Reasons.TRANSFER_OK);
    assertEq(_hook.checkTransfer(_ctx()), Reasons.NO_RULES);
    assertEq(_hook.checkTransfer(_ctxFor(_otherToken)), Reasons.TRANSFER_OK);
  }

  function test_WhenEveryRuleAccepts_ItReturnsOk() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    _mockCheck(_a, Reasons.TRANSFER_OK);
    _mockCheck(_b, Reasons.TRANSFER_OK);
    assertEq(_hook.checkTransfer(_ctx()), Reasons.TRANSFER_OK);
  }

  function test_WhenARuleRejects_ItReturnsTheFirstReasonAndShortCircuits(
    bytes32 _reason
  ) external {
    if (_reason == Reasons.TRANSFER_OK) _reason = Reasons.LOCKED_UP;
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    _mockCheck(_a, _reason);
    _mockCheck(_b, Reasons.MAX_HOLDERS);

    vm.expectCall(address(_b), abi.encodeWithSelector(IComplianceRule.check.selector), 0);
    assertEq(_hook.checkTransfer(_ctx()), _reason);
  }
}

contract ComplianceHookUnit_AfterTransfer is ComplianceHookUnitTest {
  function test_WhenCallerIsNotTheContextToken_ItReverts() external {
    address _stranger = makeAddr('stranger');
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_OnlyToken.selector, _stranger));
    vm.prank(_stranger);
    _hook.afterTransfer(_ctx());
  }

  /// @dev A token cannot run the `after_` hooks of another token's rules by naming it in the context
  function test_WhenAnotherTokenNamesThisOne_ItReverts() external {
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_OnlyToken.selector, _otherToken));
    vm.prank(_otherToken);
    _hook.afterTransfer(_ctx());
  }

  function test_WhenCalledByTheToken_ItCallsOnlyRulesThatWantAfter() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', true);
    _install(_two(_a, _b));

    _mockAndExpect(address(_b), abi.encodeCall(IComplianceRule.after_, (_ctx())), '');
    vm.expectCall(address(_a), abi.encodeWithSelector(IComplianceRule.after_.selector), 0);
    vm.prank(_token);
    _hook.afterTransfer(_ctx());
  }

  function test_WhenTwoTokensHaveRules_ItCallsOnlyTheCallersRules() external {
    IComplianceRule _a = _newRule('a', true);
    IComplianceRule _b = _newRule('b', true);
    _install(_one(_a));
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _one(_b));

    _mockAndExpect(address(_a), abi.encodeCall(IComplianceRule.after_, (_ctx())), '');
    vm.expectCall(address(_b), abi.encodeWithSelector(IComplianceRule.after_.selector), 0);
    vm.prank(_token);
    _hook.afterTransfer(_ctx());
  }

  /// @dev Regression: per-rule flags were re-read on every transfer, so a rule could change its answer after install
  function test_WhenARuleChangesWantsAfterLater_ItKeepsTheInstalledFlag() external {
    IComplianceRule _a = _newRule('a', false);
    _install(_one(_a));
    vm.mockCall(address(_a), abi.encodeCall(IComplianceRule.wantsAfter, ()), abi.encode(true));

    vm.expectCall(address(_a), abi.encodeWithSelector(IComplianceRule.after_.selector), 0);
    vm.prank(_token);
    _hook.afterTransfer(_ctx());
  }
}

contract ComplianceHookUnit_WantsAfter is ComplianceHookUnitTest {
  /// @dev `wantsAfterTransfer()` takes no token and may not read the caller (ERC-8473, policy requirement 2), so the
  ///      shared hook says yes to everyone, whatever any token's rules want
  function test_ItReturnsTrueForATokenWithAfterRulesOneWithoutAndAStranger() external {
    _install(_one(_newRule('a', true)));
    _setAdmin(_otherToken, _tokenAdmin, true);
    vm.prank(_tokenAdmin);
    _hook.setRules(_otherToken, _one(_newRule('b', false)));
    vm.prank(_token);
    assertTrue(_hook.wantsAfterTransfer());
    vm.prank(_otherToken);
    assertTrue(_hook.wantsAfterTransfer());
    vm.prank(makeAddr('stranger'));
    assertTrue(_hook.wantsAfterTransfer());
  }

  /// @dev The price of that answer: a token with no rule that wants the callback still calls it, and nothing happens
  function test_WhenATokenWithoutAfterRulesCallsAfterTransfer_NoRuleIsCalled() external {
    IComplianceRule _a = _newRule('a', false);
    _install(_one(_a));
    vm.expectCall(address(_a), abi.encodeWithSelector(IComplianceRule.after_.selector), 0);
    vm.prank(_token);
    _hook.afterTransfer(_ctx());
  }
}

contract ComplianceHookUnit_AccountChecks is ComplianceHookUnitTest {
  function _mockSend(
    IComplianceRule _rule,
    bytes32 _reason
  ) internal {
    vm.mockCall(address(_rule), abi.encodeCall(IComplianceRule.checkSend, (_token, _from)), abi.encode(_reason));
  }

  function _mockReceive(
    IComplianceRule _rule,
    bytes32 _reason
  ) internal {
    vm.mockCall(address(_rule), abi.encodeCall(IComplianceRule.checkReceive, (_token, _to)), abi.encode(_reason));
  }

  function test_WhenNoRules_BothChecksReturnNoRules() external view {
    assertEq(_hook.checkSend(_token, _from), Reasons.NO_RULES);
    assertEq(_hook.checkReceive(_token, _to), Reasons.NO_RULES);
  }

  function test_WhenEveryRuleAccepts_BothChecksReturnOk() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    _mockSend(_a, Reasons.TRANSFER_OK);
    _mockSend(_b, Reasons.TRANSFER_OK);
    _mockReceive(_a, Reasons.TRANSFER_OK);
    _mockReceive(_b, Reasons.TRANSFER_OK);
    assertEq(_hook.checkSend(_token, _from), Reasons.TRANSFER_OK);
    assertEq(_hook.checkReceive(_token, _to), Reasons.TRANSFER_OK);
  }

  function test_WhenARuleRejectsTheSender_ItReturnsTheFirstReasonAndShortCircuits(
    bytes32 _reason
  ) external {
    if (_reason == Reasons.TRANSFER_OK) _reason = Reasons.SENDER_NOT_ELIGIBLE;
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    _mockSend(_a, _reason);
    _mockSend(_b, Reasons.SENDER_NOT_ELIGIBLE);

    vm.expectCall(address(_b), abi.encodeWithSelector(IComplianceRule.checkSend.selector), 0);
    assertEq(_hook.checkSend(_token, _from), _reason);
  }

  function test_WhenARuleRejectsTheReceiver_ItReturnsTheFirstReasonAndShortCircuits(
    bytes32 _reason
  ) external {
    if (_reason == Reasons.TRANSFER_OK) _reason = Reasons.RECEIVER_NOT_VERIFIED;
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    _mockReceive(_a, _reason);
    _mockReceive(_b, Reasons.RECEIVER_NOT_VERIFIED);

    vm.expectCall(address(_b), abi.encodeWithSelector(IComplianceRule.checkReceive.selector), 0);
    assertEq(_hook.checkReceive(_token, _to), _reason);
  }

  /// @dev The account checks read the rules of the token they are asked about
  function test_WhenAnotherTokenHasRules_ThisTokenStillReturnsNoRules() external {
    IComplianceRule _a = _newRule('a', false);
    vm.prank(_otherToken);
    _hook.setRules(_otherToken, _one(_a));
    assertEq(_hook.checkSend(_token, _from), Reasons.NO_RULES);
    assertEq(_hook.checkReceive(_token, _to), Reasons.NO_RULES);
  }
}

contract ComplianceHookUnit_SupportsInterface is ComplianceHookUnitTest {
  function test_WhenQueried_ItSupportsItsInterfaces() external view {
    assertTrue(_hook.supportsInterface(type(IERC8473Policy).interfaceId));
    assertTrue(_hook.supportsInterface(type(IComplianceHook).interfaceId));
    assertTrue(_hook.supportsInterface(type(IERC165).interfaceId));
    assertFalse(_hook.supportsInterface(0xdeadbeef));
  }
}

/// @dev ERC-8473, installing a policy: what the hook does when a token installs it
contract ComplianceHookUnit_OnInstall is ComplianceHookUnitTest {
  address internal _previous = makeAddr('previousPolicy');

  function _expectRuleInstall(
    IComplianceRule _rule
  ) internal {
    vm.mockCall(address(_rule), abi.encodeWithSelector(IComplianceRule.onInstall.selector), '');
    vm.expectCall(address(_rule), abi.encodeCall(IComplianceRule.onInstall, (_token, _previous)));
  }

  /// @dev Policy requirement 15: only the token itself
  function test_WhenTheCallerIsNotTheToken_ItReverts() external {
    address _caller = makeAddr('stranger');
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_OnlyToken.selector, _caller));
    vm.prank(_caller);
    _hook.onInstall(_token, _previous, '');
  }

  /// @dev Not even the token's admin, who may call `setRules`
  function test_WhenTheCallerIsTheTokensAdmin_ItReverts() external {
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_OnlyToken.selector, _tokenAdmin));
    vm.prank(_tokenAdmin);
    _hook.onInstall(_token, _previous, '');
  }

  /// @dev The data is the token's ordered rule list
  function test_WhenTheDataHoldsARuleList_ItInstallsItInOrderAndEmits() external {
    IComplianceRule _a = _newRule('a', true);
    IComplianceRule _b = _newRule('b', false);
    _expectRuleInstall(_a);
    _expectRuleInstall(_b);
    bytes32[] memory _ids = new bytes32[](2);
    _ids[0] = keccak256('a');
    _ids[1] = keccak256('b');
    vm.expectEmit(address(_hook));
    emit IComplianceHook.RuleSetChanged(_token, _ids);
    vm.prank(_token);
    _hook.onInstall(_token, _previous, abi.encode(_two(_a, _b)));
    IComplianceRule[] memory _installed = _hook.rules(_token);
    assertEq(_installed.length, 2);
    assertEq(address(_installed[0]), address(_a));
    assertEq(address(_installed[1]), address(_b));
  }

  /// @dev A rule in the data that is not attested undoes the installation, as it does in `setRules`
  function test_WhenTheDataNamesAnUnattestedRule_ItReverts() external {
    IComplianceRule _rogue = IComplianceRule(_mockContract('rogue'));
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_rogue), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(false)
    );
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotAttested.selector, address(_rogue)));
    vm.prank(_token);
    _hook.onInstall(_token, _previous, abi.encode(_one(_rogue)));
  }

  /// @dev An installation checks every rule, the kept list too: a rule revoked since it was listed does not go live again
  function test_WhenTheDataIsEmptyAndAHeldRuleIsNoLongerAttested_ItReverts() external {
    IComplianceRule _a = _newRule('a', false);
    IComplianceRule _b = _newRule('b', false);
    _install(_two(_a, _b));
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_b), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(false)
    );
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_NotAttested.selector, address(_b)));
    vm.prank(_token);
    _hook.onInstall(_token, _previous, '');
  }

  /// @dev Empty data keeps the list the hook already holds for the token, and each rule in it is still told
  function test_WhenTheDataIsEmpty_ItKeepsTheListAndTellsEveryRule() external {
    IComplianceRule _a = _newRule('a', false);
    _install(_one(_a));
    _expectRuleInstall(_a);
    vm.prank(_token);
    _hook.onInstall(_token, _previous, '');
    assertEq(_hook.ruleCount(_token), 1);
  }

  /// @dev A rule may ask the previous policy which rules it held for the token, to tell whether it saw every movement.
  ///      When the token installs the hook it already has, with a new list, that previous policy is this hook, so every
  ///      rule is told before the new list is stored: a rule added by the data sees the list that lacked it
  function test_WhenTheSameHookIsInstalledWithANewList_TheRulesAreToldBeforeTheListIsStored() external {
    IComplianceRule _a = _newRule('a', false);
    _install(_one(_a));
    InstallObservingRule _observer = new InstallObservingRule();
    vm.mockCall(
      _registry,
      abi.encodeCall(IPolicyRegistry.isAttested, (address(_observer), IPolicyRegistry.AttestKind.RULE)),
      abi.encode(true)
    );
    vm.mockCall(address(_a), abi.encodeWithSelector(IComplianceRule.onInstall.selector), '');
    vm.prank(_token);
    _hook.onInstall(_token, address(_hook), abi.encode(_two(_a, IComplianceRule(address(_observer)))));
    assertEq(_observer.seen(), 1, 'the rule saw the new list');
    assertEq(_hook.ruleCount(_token), 2);
  }

  /// @dev The data is checked before any rule in it is called
  function test_WhenTheDataHoldsTooManyRules_ItRevertsBeforeCallingAny() external {
    IComplianceRule[] memory _many = new IComplianceRule[](17);
    for (uint256 _i; _i < 17; ++_i) {
      _many[_i] = IComplianceRule(makeAddr(string.concat('rule', vm.toString(_i))));
    }
    vm.expectRevert(abi.encodeWithSelector(IComplianceHook.ComplianceHook_TooManyRules.selector, 17));
    vm.prank(_token);
    _hook.onInstall(_token, _previous, abi.encode(_many));
  }

  /// @dev A rule that refuses to go live undoes the installation
  function test_WhenARuleRevertsItsOnInstall_ItReverts() external {
    IComplianceRule _a = _newRule('a', false);
    vm.mockCallRevert(address(_a), abi.encodeWithSelector(IComplianceRule.onInstall.selector), 'stale');
    vm.expectRevert('stale');
    vm.prank(_token);
    _hook.onInstall(_token, _previous, abi.encode(_one(_a)));
  }

  /// @dev One token's installation leaves another token's rules alone
  function test_WhenOneTokenInstalls_AnotherTokenKeepsItsRules() external {
    _setAdmin(_otherToken, _tokenAdmin, true);
    IComplianceRule _a = _newRule('a', false);
    vm.prank(_tokenAdmin);
    _hook.setRules(_otherToken, _one(_a));
    IComplianceRule _b = _newRule('b', false);
    vm.mockCall(address(_b), abi.encodeWithSelector(IComplianceRule.onInstall.selector), '');
    vm.prank(_token);
    _hook.onInstall(_token, _previous, abi.encode(_one(_b)));
    assertEq(address(_hook.rules(_otherToken)[0]), address(_a));
  }

  /// @dev Policy requirement 2: the answer does not depend on who asks, so a hook shared by many tokens says yes for
  ///      all of them, and `afterTransfer` does nothing for a token with no rule that wants it
  function test_TheCallbackFlagIsTrueWhoeverAsks(
    address _caller
  ) external {
    vm.prank(_caller);
    assertTrue(_hook.wantsAfterTransfer());
  }

  /// @dev Policy requirement 13
  function test_ItAnswersThePolicyInterfaceId() external view {
    assertTrue(_hook.supportsInterface(0x9cb56a99));
  }
}
