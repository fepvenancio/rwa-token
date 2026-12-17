// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {IERC165} from '@openzeppelin/contracts/utils/introspection/IERC165.sol';
import {Test} from 'forge-std/Test.sol';

import {Reasons} from 'interfaces/Errors.sol';
import {IComplianceHook} from 'interfaces/IComplianceHook.sol';
import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {ICredentialRegistry} from 'interfaces/ICredentialRegistry.sol';
import {IERC7943Fungible} from 'interfaces/IERC7943Fungible.sol';
import {IERC8473} from 'interfaces/IERC8473.sol';
import {ILienAgent} from 'interfaces/ILienAgent.sol';
import {IPolicyGated} from 'interfaces/IPolicyGated.sol';
import {IPolicyRegistry} from 'interfaces/IPolicyRegistry.sol';
import {Quals} from 'interfaces/Quals.sol';

import {ProxyDeployer} from 'contracts/deploy/ProxyDeployer.sol';
import {Fund} from 'contracts/fund/Fund.sol';
import {PolicyRegistry} from 'contracts/governance/PolicyRegistry.sol';
import {ComplianceHook} from 'contracts/hooks/ComplianceHook.sol';
import {CredentialRule} from 'contracts/hooks/rules/CredentialRule.sol';
import {ExecutedOnlyRule} from 'contracts/hooks/rules/ExecutedOnlyRule.sol';
import {FundHoldersRule} from 'contracts/hooks/rules/FundHoldersRule.sol';
import {HolderRestrictionRule} from 'contracts/hooks/rules/HolderRestrictionRule.sol';
import {MinPositionRule} from 'contracts/hooks/rules/MinPositionRule.sol';
import {CredentialRegistry} from 'contracts/identity/CredentialRegistry.sol';
import {LienAgent} from 'contracts/liens/LienAgent.sol';
import {Gated721} from 'contracts/tokens/Gated721.sol';
import {GatedToken} from 'contracts/tokens/GatedToken.sol';
import {Gated4626Vault} from 'contracts/vaults/Gated4626Vault.sol';
import {Gated7540Vault} from 'contracts/vaults/Gated7540Vault.sol';
import {MockAsset} from 'test/mocks/MockAsset.sol';

/**
 * @notice A token that answers everything the lien agent asks, is the beneficiary of a lien on itself, and seizes again
 *         from inside the forced transfer of its own seizure
 */
contract ReenteringLienToken {
  LienAgent internal immutable _AGENT;
  uint256 public forced;
  uint256 internal _lienId;
  uint256 internal _again;
  bool internal _refuses;
  bool internal _unenforced;

  constructor(
    LienAgent _agent
  ) {
    _AGENT = _agent;
  }

  /// @notice Seizes `_first` from the lien, and `_second` more from inside that seizure's forced transfer
  function seizeTwice(
    uint256 _id,
    uint256 _first,
    uint256 _second
  ) external {
    _lienId = _id;
    _again = _second;
    _AGENT.seize(_id, _first);
  }

  /// @notice Makes `forcedTransfer` answer false and move nothing
  function refuse() external {
    _refuses = true;
  }

  /// @notice Flips enforcement off so `isEnforced` becomes false without mock cheatcodes
  function dropEnforcement() external {
    _unenforced = true;
  }

  function forcedTransfer(
    address,
    address,
    uint256 _amount
  ) external returns (bool _result) {
    if (_refuses) return false;
    forced += _amount;
    uint256 _second = _again;
    if (_second != 0) {
      _again = 0;
      _AGENT.seize(_lienId, _second);
    }
    _result = true;
  }

  function rules(
    address
  ) external view returns (IComplianceRule[] memory _list) {
    _list = new IComplianceRule[](1);
    _list[0] = _AGENT.RULE();
  }

  function policy() external view returns (address _hook) {
    _hook = address(this);
  }

  function balanceOf(
    address
  ) external pure returns (uint256 _balance) {
    _balance = 1000;
  }

  function canSend(
    address
  ) external pure returns (bool _allowed) {
    _allowed = true;
  }

  function canTransferWithReason(
    address,
    address,
    uint256
  ) external pure returns (bool _ok, bytes32 _reason) {
    (_ok, _reason) = (true, Reasons.TRANSFER_OK);
  }

  function hasRole(
    bytes32,
    address
  ) external view returns (bool _has) {
    _has = !_unenforced;
  }

  function supportsInterface(
    bytes4 _interfaceId
  ) external pure returns (bool _supported) {
    _supported = _interfaceId == type(IPolicyGated).interfaceId || _interfaceId == type(IERC165).interfaceId;
  }
}

/**
 * @notice A token and hook whose `policy` and `rules` views can be flipped to write storage so `staticcall` rejects
 *         them
 */
contract WritingMonitorTarget {
  LienAgent internal immutable _AGENT;
  uint256 public writes;
  bool public writeOnPolicy;
  bool public writeOnRules;

  constructor(
    LienAgent _agent
  ) {
    _AGENT = _agent;
  }

  /// @notice Enables storage writes inside `policy` or `rules`
  function setWriteFlags(
    bool _onPolicy,
    bool _onRules
  ) external {
    writeOnPolicy = _onPolicy;
    writeOnRules = _onRules;
  }

  function policy() external returns (address _hook) {
    if (writeOnPolicy) ++writes;
    _hook = address(this);
  }

  function rules(
    address
  ) external returns (IComplianceRule[] memory _list) {
    if (writeOnRules) ++writes;
    _list = new IComplianceRule[](1);
    _list[0] = _AGENT.RULE();
  }

  function balanceOf(
    address
  ) external pure returns (uint256 _balance) {
    _balance = 1000;
  }

  function canSend(
    address
  ) external pure returns (bool _allowed) {
    _allowed = true;
  }

  function hasRole(
    bytes32,
    address
  ) external pure returns (bool _has) {
    _has = true;
  }

  function supportsInterface(
    bytes4 _interfaceId
  ) external pure returns (bool _supported) {
    _supported = _interfaceId == type(IPolicyGated).interfaceId || _interfaceId == type(IERC165).interfaceId;
  }
}

/**
 * @notice The lien agent on a real token: a `GatedToken` behind the real credential registry, `CredentialRule`,
 *         `HolderRestrictionRule`, the agent's own `EncumbranceRule` and the hook. This test contract is the token's
 *         admin and the attester
 */
abstract contract LienAgentTest is Test {
  uint64 internal constant _FOREVER = type(uint64).max;
  bytes32 internal constant _AGENT_ROLE = keccak256('AGENT_ROLE');
  bytes32 internal constant _BURNER_ROLE = keccak256('BURNER_ROLE');
  bytes32 internal constant _MINTER_ROLE = keccak256('MINTER_ROLE');
  uint256 internal constant _HELD = 1000e18;

  PolicyRegistry internal _registry;
  CredentialRegistry internal _creds;
  CredentialRule internal _rule;
  HolderRestrictionRule internal _restriction;
  ComplianceHook internal _hook;
  ProxyDeployer internal _deployer;
  address internal _tokenImpl;
  GatedToken internal _token;
  LienAgent internal _liens;
  IComplianceRule[] internal _rules;

  address internal _guardian = makeAddr('guardian');
  address internal _agent = makeAddr('agent');
  address internal _burner = makeAddr('burner');
  address internal _alice = makeAddr('alice');
  address internal _bob = makeAddr('bob');
  address internal _lenderOne = makeAddr('lenderOne');
  address internal _lenderTwo = makeAddr('lenderTwo');
  address internal _quarantine = makeAddr('quarantine');
  address internal _stranger = makeAddr('stranger');

  function setUp() public virtual {
    _registry = new PolicyRegistry(address(this), address(this));
    _creds = new CredentialRegistry(address(this), _guardian);
    _creds.addAttester(address(this), type(uint32).max);
    _rule = new CredentialRule(_creds);
    _restriction = new HolderRestrictionRule();
    _liens = new LienAgent();
    _registry.attest(address(_rule).codehash, IPolicyRegistry.AttestKind.RULE, '');
    _registry.attest(address(_restriction).codehash, IPolicyRegistry.AttestKind.RULE, '');
    _registry.attest(address(_liens.RULE()).codehash, IPolicyRegistry.AttestKind.RULE, '');
    _hook = new ComplianceHook(_registry);
    _registry.attest(address(_hook).codehash, IPolicyRegistry.AttestKind.HOOK, '');
    _deployer = new ProxyDeployer(address(this), _registry);
    _rules.push(_rule);
    _rules.push(_restriction);
    _rules.push(_liens.RULE());

    _tokenImpl = address(new GatedToken());
    _registry.attest(_tokenImpl.codehash, IPolicyRegistry.AttestKind.IMPLEMENTATION, '');
    _token = _newToken('gBOND', _rules);
    _token.grantRole(_AGENT_ROLE, address(_liens));

    // The lien agent holds nothing, so it needs no credential.
    address[5] memory _admitted = [_alice, _bob, _lenderOne, _lenderTwo, _quarantine];
    for (uint256 _i; _i < _admitted.length; ++_i) {
      _creds.set(_admitted[_i], _FOREVER, Quals.KYC, 0);
    }
    _token.mint(_alice, _HELD);
  }

  /// @notice A token with the given rules, on which this contract mints and `_agent` and `_burner` hold their roles
  function _newToken(
    string memory _symbol,
    IComplianceRule[] memory _list
  ) internal returns (GatedToken _deployed) {
    _deployed = GatedToken(
      _deployer.deploy(
        _symbol,
        _tokenImpl,
        abi.encodeCall(
          GatedToken.initialize,
          (_symbol, _symbol, 18, address(this), _guardian, address(_registry), address(_hook), _list)
        ),
        address(_hook),
        _list
      )
    );
    _rule.setPolicy(address(_deployed), Quals.KYC, 0, 0, 1);
    _deployed.grantRole(_AGENT_ROLE, _agent);
    _deployed.grantRole(_BURNER_ROLE, _burner);
    _deployed.grantRole(_MINTER_ROLE, address(this));
  }

  function _pledge(
    address _beneficiary,
    uint256 _amount
  ) internal returns (uint256 _lienId) {
    vm.prank(_alice);
    _lienId = _liens.pledge(address(_token), _amount, _beneficiary);
  }

  function _rejected(
    bytes32 _reason
  ) internal pure returns (bytes memory _error) {
    _error = abi.encodeWithSelector(IERC8473.ERC8473PolicyRejected.selector, _reason);
  }

  function _refused(
    bytes32 _reason
  ) internal pure returns (bytes memory _error) {
    _error = abi.encodeWithSelector(ILienAgent.LienAgent_SeizureRefused.selector, _reason);
  }

  function _unauthorized(
    address _caller
  ) internal pure returns (bytes memory _error) {
    _error = abi.encodeWithSelector(ILienAgent.LienAgent_Unauthorized.selector, _caller);
  }

  function _notEnforced(
    address _notHeld
  ) internal pure returns (bytes memory _error) {
    _error = abi.encodeWithSelector(ILienAgent.LienAgent_NotEnforced.selector, _notHeld);
  }

  /// @notice The lien, the pledged total and the pledgor's balance are what they were before a refused call
  function _assertLien(
    uint256 _lienId,
    address _beneficiary,
    uint256 _amount
  ) internal view {
    ILienAgent.Lien memory _lien = _liens.lienOf(_lienId);
    assertEq(_lien.token, address(_token), 'token');
    assertEq(_lien.pledgor, _alice, 'pledgor');
    assertEq(_lien.beneficiary, _beneficiary, 'beneficiary');
    assertEq(_lien.amount, _amount, 'amount');
  }
}

contract LienAgent_Pledge is LienAgentTest {
  function test_TheAgentCreatesItsRuleAndHoldsTheRole() public view {
    assertEq(_liens.RULE().AGENT(), address(_liens));
    assertEq(_liens.AGENT_ROLE(), _AGENT_ROLE);
    assertTrue(_liens.isEnforced(address(_token)));
    assertEq(_liens.lienCount(), 0);
  }

  function test_APledgeOpensALienAndNothingMoves() public {
    vm.expectEmit(address(_liens));
    emit ILienAgent.LienOpened(1, address(_token), _alice, _lenderOne, 400e18);
    uint256 _lienId = _pledge(_lenderOne, 400e18);

    assertEq(_lienId, 1);
    assertEq(_liens.lienCount(), 1);
    _assertLien(1, _lenderOne, 400e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 400e18);
    assertEq(_token.balanceOf(_alice), _HELD);
    assertEq(_token.balanceOf(address(_liens)), 0);
    assertEq(_token.balanceOf(_lenderOne), 0);
  }

  function test_TheHolderCannotMoveWhatItPledgedAndCanMoveTheRest() public {
    _pledge(_lenderOne, 400e18);

    (bool _ok, bytes32 _reason) = _token.canTransferWithReason(_alice, _bob, 600e18 + 1);
    assertFalse(_ok);
    assertEq(_reason, Reasons.ENCUMBERED);
    assertFalse(_token.canTransfer(_alice, _bob, 600e18 + 1));
    assertTrue(_token.canTransfer(_alice, _bob, 600e18));

    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, 600e18 + 1);
    _token.transfer(_bob, 600e18);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, 1);
    vm.stopPrank();
    assertEq(_token.balanceOf(_bob), 600e18);
    assertEq(_token.balanceOf(_alice), 400e18);
  }

  function test_ASpenderCannotMoveWhatTheHolderPledged() public {
    _pledge(_lenderOne, 400e18);
    vm.prank(_alice);
    _token.approve(_lenderOne, type(uint256).max);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transferFrom(_alice, _lenderOne, 600e18 + 1);
    _token.transferFrom(_alice, _lenderOne, 600e18);
    vm.stopPrank();
  }

  function testFuzz_AHolderMovesExactlyWhatItHasNotPledgedAndThePreflightAgrees(
    uint256 _pledgedAmount,
    uint256 _amount
  ) public {
    _pledgedAmount = bound(_pledgedAmount, 1, _HELD);
    _amount = bound(_amount, 0, _HELD);
    _pledge(_lenderOne, _pledgedAmount);

    bool _fits = _amount <= _HELD - _pledgedAmount;
    (bool _ok, bytes32 _reason) = _token.canTransferWithReason(_alice, _bob, _amount);
    assertEq(_ok, _fits);
    assertEq(_reason, _fits ? Reasons.TRANSFER_OK : Reasons.ENCUMBERED);
    assertEq(_token.canTransfer(_alice, _bob, _amount), _fits);

    if (!_fits) vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    vm.prank(_alice);
    _token.transfer(_bob, _amount);
    assertEq(_token.balanceOf(_bob), _fits ? _amount : 0);
    assertGe(_token.balanceOf(_alice), _liens.pledgedOf(address(_token), _alice));
  }

  function test_TheHolderCannotReleaseSeizeAssignOrCancelItsOwnLien() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.startPrank(_alice);
    vm.expectRevert(_unauthorized(_alice));
    _liens.release(_lienId, 1);
    vm.expectRevert(_unauthorized(_alice));
    _liens.seize(_lienId, 1);
    vm.expectRevert(_unauthorized(_alice));
    _liens.assign(_lienId, _alice);
    vm.expectRevert(_unauthorized(_alice));
    _liens.cancel(_lienId);
    vm.stopPrank();
    _assertLien(_lienId, _lenderOne, 400e18);
  }

  function test_OnlyThePledgorAddsToALien() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.expectRevert(_unauthorized(_lenderOne));
    vm.prank(_lenderOne);
    _liens.increase(_lienId, 1);

    vm.expectEmit(address(_liens));
    emit ILienAgent.LienIncreased(_lienId, 100e18);
    vm.prank(_alice);
    _liens.increase(_lienId, 100e18);
    _assertLien(_lienId, _lenderOne, 500e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 500e18);
    assertEq(_token.balanceOf(_alice), _HELD);
  }

  function test_AHolderCannotPledgeWhatItAlreadyPledgedOrDoesNotHave() public {
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsUnpledged.selector, _alice, _HELD + 1, _HELD));
    _pledge(_lenderOne, _HELD + 1);

    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsUnpledged.selector, _alice, 600e18 + 1, 600e18));
    _pledge(_lenderTwo, 600e18 + 1);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsUnpledged.selector, _alice, 600e18 + 1, 600e18));
    vm.prank(_alice);
    _liens.increase(_lienId, 600e18 + 1);

    _pledge(_lenderTwo, 600e18);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsUnpledged.selector, _alice, 1, 0));
    vm.prank(_alice);
    _liens.increase(_lienId, 1);
    assertEq(_liens.pledgedOf(address(_token), _alice), _HELD);
    assertEq(_liens.lienCount(), 2);
  }

  /// @notice Neither a new lien nor more on the one it has, and the books stay as they were
  function _assertAliceCannotPledge(
    uint256 _lienId
  ) internal {
    bytes memory _error = abi.encodeWithSelector(ILienAgent.LienAgent_CannotSend.selector, _alice);
    assertFalse(_token.canSend(_alice));
    vm.startPrank(_alice);
    vm.expectRevert(_error);
    _liens.pledge(address(_token), 1, _lenderOne);
    vm.expectRevert(_error);
    _liens.pledge(address(_token), 1, _alice);
    vm.expectRevert(_error);
    _liens.increase(_lienId, 1);
    vm.stopPrank();
    assertEq(_liens.pledgedOf(address(_token), _alice), 400e18);
    assertEq(_liens.lienCount(), 1);
  }

  function test_NoLienIsOpenedWhileTheTokenIsPaused() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.prank(_guardian);
    _token.pause();
    _assertAliceCannotPledge(_lienId);
    _token.unpause();
    _pledge(_lenderOne, 1);
  }

  function test_AFrozenHolderOpensNoLien() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.prank(_agent);
    _restriction.setFrozen(address(_token), _alice, true);
    _assertAliceCannotPledge(_lienId);
    vm.prank(_agent);
    _restriction.setFrozen(address(_token), _alice, false);
    _pledge(_lenderOne, 1);
  }

  function test_AHolderWhoseCredentialIsBlockedOpensNoLien() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    _creds.setStatus(_alice, ICredentialRegistry.Status.BLOCKED);
    _assertAliceCannotPledge(_lienId);
  }

  function test_AHolderInsideItsLockupOpensNoLienUntilItEnds() public {
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    vm.prank(_agent);
    _restriction.setLockup(address(_token), _alice, block.timestamp + 365 days);
    _assertAliceCannotPledge(_lienId);
    vm.warp(block.timestamp + 365 days);
    _pledge(_lenderOne, 1);
  }

  function test_AFrozenAmountAloneDoesNotStopAPledge() public {
    vm.prank(_agent);
    _token.setFrozenTokens(_alice, _HELD);
    assertTrue(_token.canSend(_alice));
    uint256 _lienId = _pledge(_lenderOne, 400e18);
    _assertLien(_lienId, _lenderOne, 400e18);
  }

  function test_APledgeToOneselfIsAllowedAndFreedAtWill() public {
    uint256 _lienId = _pledge(_alice, 400e18);
    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, _HELD);
    _liens.release(_lienId, 400e18);
    _token.transfer(_bob, _HELD);
    vm.stopPrank();
  }

  function test_AZeroValueIsRefusedEverywhere() public {
    bytes memory _invalid = abi.encodeWithSelector(ILienAgent.LienAgent_InvalidValue.selector);
    vm.startPrank(_alice);
    vm.expectRevert(_invalid);
    _liens.pledge(address(0), 1, _lenderOne);
    vm.expectRevert(_invalid);
    _liens.pledge(address(_token), 0, _lenderOne);
    vm.expectRevert(_invalid);
    _liens.pledge(address(_token), 1, address(0));
    vm.expectRevert(_invalid);
    _liens.pledge(address(_token), 1, address(_liens));
    uint256 _lienId = _liens.pledge(address(_token), 400e18, _lenderOne);
    vm.expectRevert(_invalid);
    _liens.increase(_lienId, 0);
    vm.stopPrank();

    vm.startPrank(_lenderOne);
    vm.expectRevert(_invalid);
    _liens.release(_lienId, 0);
    vm.expectRevert(_invalid);
    _liens.seize(_lienId, 0);
    vm.expectRevert(_invalid);
    _liens.assign(_lienId, address(0));
    vm.expectRevert(_invalid);
    _liens.assign(_lienId, address(_liens));
    vm.stopPrank();
    _assertLien(_lienId, _lenderOne, 400e18);
    assertEq(_liens.lienCount(), 1);
  }

  function test_ALienThatNeverExistedIsNoLien() public {
    bytes memory _noLien = abi.encodeWithSelector(ILienAgent.LienAgent_NoLien.selector, 99);
    vm.expectRevert(_noLien);
    _liens.increase(99, 1);
    vm.expectRevert(_noLien);
    _liens.release(99, 1);
    vm.expectRevert(_noLien);
    _liens.seize(99, 1);
    vm.expectRevert(_noLien);
    _liens.assign(99, _bob);
    vm.expectRevert(_noLien);
    vm.prank(_agent);
    _liens.cancel(99);
    assertEq(_liens.lienOf(99).pledgor, address(0));
  }
}

/// @notice The tokens on which a lien would bind nobody, or move the wrong thing
contract LienAgent_NotEnforced is LienAgentTest {
  function test_APlainTokenAndAnAddressWithNoCodeAreRefused() public {
    MockAsset _plain = new MockAsset(6);
    _plain.mint(_alice, 100);
    assertFalse(_liens.isEnforced(address(_plain)));
    vm.expectRevert(_notEnforced(address(_plain)));
    vm.prank(_alice);
    _liens.pledge(address(_plain), 100, _lenderOne);

    assertFalse(_liens.isEnforced(_stranger));
    vm.expectRevert(_notEnforced(_stranger));
    vm.prank(_alice);
    _liens.pledge(_stranger, 100, _lenderOne);
  }

  function test_AContractThatRevertsOnEveryCallIsNotEnforcedAndNothingReverts() public {
    address _broken = makeAddr('broken');
    vm.etch(_broken, hex'fe');
    assertFalse(_liens.isEnforced(_broken));
  }

  function test_AGatedTokenThatDoesNotListTheRuleIsRefused() public {
    IComplianceRule[] memory _without = new IComplianceRule[](2);
    (_without[0], _without[1]) = (_rule, _restriction);
    GatedToken _other = _newToken('gOTHER', _without);
    _other.grantRole(_AGENT_ROLE, address(_liens));
    _other.mint(_alice, 100);

    assertFalse(_liens.isEnforced(address(_other)));
    vm.expectRevert(_notEnforced(address(_other)));
    vm.prank(_alice);
    _liens.pledge(address(_other), 100, _lenderOne);
  }

  function test_AGatedTokenOnWhichTheAgentHoldsNoRoleIsRefused() public {
    GatedToken _other = _newToken('gOTHER', _rules);
    _other.mint(_alice, 100);

    assertFalse(_liens.isEnforced(address(_other)));
    vm.expectRevert(_notEnforced(address(_other)));
    vm.prank(_alice);
    _liens.pledge(address(_other), 100, _lenderOne);

    _other.grantRole(_AGENT_ROLE, address(_liens));
    assertTrue(_liens.isEnforced(address(_other)));
    vm.prank(_alice);
    _liens.pledge(address(_other), 100, _lenderOne);
  }

  function test_ANonFungibleTokenIsRefusedThoughItListsTheRuleAndGivesTheRole() public {
    // Its `forcedTransfer` has the same selector and takes a token id where a fungible token takes an amount.
    address _impl = address(new Gated721());
    _registry.attest(_impl.codehash, IPolicyRegistry.AttestKind.IMPLEMENTATION, '');
    Gated721 _deed = Gated721(
      _deployer.deploy(
        'gDEED',
        _impl,
        abi.encodeCall(
          Gated721.initialize, ('Deed', 'gDEED', address(this), _guardian, address(_registry), address(_hook), _rules)
        ),
        address(_hook),
        _rules
      )
    );
    _deed.grantRole(_AGENT_ROLE, address(_liens));
    assertEq(address(_hook.rules(address(_deed))[2]), address(_liens.RULE()));
    assertTrue(_deed.hasRole(_AGENT_ROLE, address(_liens)));

    assertFalse(_liens.isEnforced(address(_deed)));
    vm.expectRevert(_notEnforced(address(_deed)));
    vm.prank(_alice);
    _liens.pledge(address(_deed), 1, _lenderOne);
  }
}

contract LienAgent_Beneficiary is LienAgentTest {
  uint256 internal _one;
  uint256 internal _two;

  function setUp() public override {
    super.setUp();
    _one = _pledge(_lenderOne, 400e18);
    _two = _pledge(_lenderTwo, 300e18);
  }

  function test_TwoLendersHoldLiensOnOneHolderAndNeitherTouchesTheOthers() public {
    assertEq(_liens.pledgedOf(address(_token), _alice), 700e18);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_unauthorized(_lenderOne));
    _liens.release(_two, 1);
    vm.expectRevert(_unauthorized(_lenderOne));
    _liens.seize(_two, 1);
    vm.expectRevert(_unauthorized(_lenderOne));
    _liens.assign(_two, _lenderOne);
    vm.stopPrank();

    vm.prank(_lenderOne);
    _liens.seize(_one, 400e18);
    _assertLien(_two, _lenderTwo, 300e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 300e18);
    assertEq(_token.balanceOf(_lenderTwo), 0);
  }

  function test_AReleaseInPartsFreesThePledgorAndNeverGoesPastTheAmount() public {
    vm.startPrank(_lenderOne);
    vm.expectEmit(address(_liens));
    emit ILienAgent.LienReleased(_one, 100e18);
    _liens.release(_one, 100e18);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsLien.selector, _one, 300e18 + 1, 300e18));
    _liens.release(_one, 300e18 + 1);
    vm.stopPrank();
    _assertLien(_one, _lenderOne, 300e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 600e18);
    assertEq(_token.balanceOf(_alice), _HELD);
    assertEq(_token.balanceOf(_lenderOne), 0);

    // What was freed moves, and not one unit more.
    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, 400e18 + 1);
    _token.transfer(_bob, 400e18);
    vm.stopPrank();

    // A lien that holds nothing is closed.
    vm.startPrank(_lenderOne);
    _liens.release(_one, 300e18);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_NoLien.selector, _one));
    _liens.release(_one, 1);
    vm.stopPrank();
    assertEq(_liens.lienOf(_one).pledgor, address(0));
    assertEq(_liens.lienOf(_one).token, address(0));
    assertEq(_liens.pledgedOf(address(_token), _alice), 300e18);
    assertEq(_liens.lienCount(), 2);
  }

  function test_ASeizureInPartsGoesToTheBeneficiaryAndNeverPastTheAmount() public {
    vm.startPrank(_lenderOne);
    vm.expectEmit(address(_liens));
    emit ILienAgent.LienSeized(_one, _lenderOne, 100e18);
    vm.expectEmit(address(_token));
    emit IERC20.Transfer(_alice, _lenderOne, 100e18);
    vm.expectEmit(address(_token));
    emit IERC7943Fungible.ForcedTransfer(_alice, _lenderOne, 100e18);
    vm.expectEmit(address(_token));
    emit IPolicyGated.ForcedTransferBy(_alice, _lenderOne, 100e18, address(_liens));
    _liens.seize(_one, 100e18);

    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsLien.selector, _one, 300e18 + 1, 300e18));
    _liens.seize(_one, 300e18 + 1);
    vm.stopPrank();
    assertEq(_token.balanceOf(_lenderOne), 100e18);
    assertEq(_token.balanceOf(_alice), 900e18);
    _assertLien(_one, _lenderOne, 300e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 600e18);

    // The seized amount came out of the pledged part: the holder still moves 300 and no more.
    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, 300e18 + 1);
    _token.transfer(_bob, 300e18);
    vm.stopPrank();

    vm.startPrank(_lenderOne);
    _liens.seize(_one, 300e18);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_NoLien.selector, _one));
    _liens.seize(_one, 1);
    vm.stopPrank();
    assertEq(_token.balanceOf(_lenderOne), 400e18);
    assertEq(_token.balanceOf(_alice), 300e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 300e18);
    assertEq(_token.balanceOf(address(_liens)), 0);
  }

  function test_NobodyButTheBeneficiarySeizes() public {
    address[5] memory _callers = [_alice, _lenderTwo, _stranger, _agent, address(this)];
    for (uint256 _i; _i < _callers.length; ++_i) {
      vm.expectRevert(_unauthorized(_callers[_i]));
      vm.prank(_callers[_i]);
      _liens.seize(_one, 1);
    }
    assertEq(_token.balanceOf(_alice), _HELD);
  }

  function test_APaymentFromTheHolderToItsLenderLeavesTheLienAsItWas() public {
    vm.prank(_alice);
    _token.transfer(_lenderOne, 300e18);
    _assertLien(_one, _lenderOne, 400e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 700e18);
    assertEq(_token.balanceOf(_alice), 700e18);
  }

  function test_ABeneficiaryThePolicyRefusesCannotSeizeAndCanAfterAssigning() public {
    uint256 _three = _pledge(_stranger, 100e18);
    vm.startPrank(_stranger);
    vm.expectRevert(_refused(Reasons.RECEIVER_NOT_VERIFIED));
    _liens.seize(_three, 100e18);

    vm.expectEmit(address(_liens));
    emit ILienAgent.LienAssigned(_three, _stranger, _lenderTwo);
    _liens.assign(_three, _lenderTwo);
    vm.expectRevert(_unauthorized(_stranger));
    _liens.seize(_three, 1);
    vm.stopPrank();
    _assertLien(_three, _lenderTwo, 100e18);

    vm.prank(_lenderTwo);
    _liens.seize(_three, 100e18);
    assertEq(_token.balanceOf(_lenderTwo), 100e18);
    assertEq(_token.balanceOf(_stranger), 0);
  }

  function test_ABeneficiaryWhoseCredentialIsBlockedCannotSeizeAndTheLienStays() public {
    _creds.setStatus(_lenderOne, ICredentialRegistry.Status.BLOCKED);
    (, bytes32 _reason) = _token.canTransferWithReason(_alice, _lenderOne, 400e18);
    assertTrue(_reason != Reasons.TRANSFER_OK);
    vm.expectRevert(_refused(_reason));
    vm.prank(_lenderOne);
    _liens.seize(_one, 400e18);
    _assertLien(_one, _lenderOne, 400e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 700e18);
    assertEq(_token.balanceOf(_alice), _HELD);
  }

  function test_NothingIsSeizedWhileTheTokenIsPausedAndAReleaseStillWorks() public {
    vm.prank(_guardian);
    _token.pause();
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.PAUSED));
    _liens.seize(_one, 1);
    _assertLien(_one, _lenderOne, 400e18);
    assertEq(_token.balanceOf(_alice), _HELD);
    // A release moves nothing.
    _liens.release(_one, 400e18);
    vm.stopPrank();
    assertEq(_liens.pledgedOf(address(_token), _alice), 300e18);
  }

  function test_ASeizureWaitsForThePledgorsLockup() public {
    vm.prank(_agent);
    _restriction.setLockup(address(_token), _alice, block.timestamp + 30 days);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.LOCKED_UP));
    _liens.seize(_one, 400e18);
    _assertLien(_one, _lenderOne, 400e18);
    assertEq(_token.balanceOf(_alice), _HELD);

    vm.warp(block.timestamp + 30 days);
    _liens.seize(_one, 400e18);
    vm.stopPrank();
    assertEq(_token.balanceOf(_lenderOne), 400e18);
  }

  function test_AHolderLockedAfterItPledgedToAnAccompliceDoesNotGetOut() public {
    uint256 _three = _pledge(_bob, 300e18);
    vm.prank(_agent);
    _restriction.setLockup(address(_token), _alice, block.timestamp + 365 days);
    vm.expectRevert(_refused(Reasons.LOCKED_UP));
    vm.prank(_bob);
    _liens.seize(_three, 300e18);
    assertEq(_token.balanceOf(_alice), _HELD);
    assertEq(_token.balanceOf(_bob), 0);
  }

  function test_AFrozenPledgorAndAFrozenBeneficiaryAreRefused() public {
    vm.prank(_agent);
    _restriction.setFrozen(address(_token), _alice, true);
    vm.expectRevert(_refused(Reasons.SENDER_FROZEN));
    vm.prank(_lenderOne);
    _liens.seize(_one, 1);

    vm.startPrank(_agent);
    _restriction.setFrozen(address(_token), _alice, false);
    _restriction.setFrozen(address(_token), _lenderOne, true);
    vm.stopPrank();
    vm.expectRevert(_refused(Reasons.RECEIVER_FROZEN));
    vm.prank(_lenderOne);
    _liens.seize(_one, 1);
    _assertLien(_one, _lenderOne, 400e18);
    assertEq(_token.balanceOf(_alice), _HELD);
  }

  function test_ASeizureTakesNoFrozenTokensAndLeavesTheFrozenAmount() public {
    vm.prank(_agent);
    _token.setFrozenTokens(_alice, 800e18);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.INSUFFICIENT_UNFROZEN));
    _liens.seize(_one, 200e18 + 1);
    _assertLien(_one, _lenderOne, 400e18);
    _liens.seize(_one, 200e18);
    vm.stopPrank();
    assertEq(_token.getFrozenTokens(_alice), 800e18);
    assertEq(_token.balanceOf(_alice), 800e18);
    assertEq(_token.balanceOf(_lenderOne), 200e18);
    _assertLien(_one, _lenderOne, 200e18);
  }

  function test_AFrozenAmountAndALienOverlapAndTheLargerBinds() public {
    // 700 pledged and 800 frozen of 1000: the holder moves 200, not 300 and not nothing.
    vm.prank(_agent);
    _token.setFrozenTokens(_alice, 800e18);
    vm.startPrank(_alice);
    vm.expectRevert(
      abi.encodeWithSelector(IERC7943Fungible.ERC7943InsufficientUnfrozenBalance.selector, _alice, 200e18 + 1, 200e18)
    );
    _token.transfer(_bob, 200e18 + 1);
    _token.transfer(_bob, 200e18);
    vm.stopPrank();

    // 700 pledged and 100 frozen of the 800 left: the lien binds, at 100.
    vm.prank(_agent);
    _token.setFrozenTokens(_alice, 100e18);
    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.transfer(_bob, 100e18 + 1);
    _token.transfer(_bob, 100e18);
    vm.stopPrank();
  }

  function test_ATokenWhoseForcedTransferAnswersFalseLeavesTheLienAsItWas() public {
    ReenteringLienToken _fake = new ReenteringLienToken(_liens);
    vm.prank(_alice);
    uint256 _three = _liens.pledge(address(_fake), 100, address(_fake));
    _fake.refuse();
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_NotMoved.selector));
    _fake.seizeTwice(_three, 60, 0);
    assertEq(_liens.lienOf(_three).amount, 100);
    assertEq(_liens.pledgedOf(address(_fake), _alice), 100);
  }

  function test_ATokenThatReentersFromItsForcedTransferTakesNoMoreThanTheLien() public {
    ReenteringLienToken _fake = new ReenteringLienToken(_liens);
    assertTrue(_liens.isEnforced(address(_fake)));
    vm.prank(_alice);
    uint256 _three = _liens.pledge(address(_fake), 100, address(_fake));

    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsLien.selector, _three, 60, 40));
    _fake.seizeTwice(_three, 60, 60);
    assertEq(_fake.forced(), 0);
    assertEq(_liens.lienOf(_three).amount, 100);

    _fake.seizeTwice(_three, 60, 40);
    assertEq(_fake.forced(), 100);
    assertEq(_liens.lienOf(_three).pledgor, address(0));
    assertEq(_liens.pledgedOf(address(_fake), _alice), 0);
    // The real token's liens are another key.
    assertEq(_liens.pledgedOf(address(_token), _alice), 700e18);
  }
}

/// @notice The token's own enforcement, and the two things its timelock can take back
contract LienAgent_Enforcement is LienAgentTest {
  uint256 internal _one;

  function setUp() public override {
    super.setUp();
    _one = _pledge(_lenderOne, 400e18);
  }

  function test_TheTokensAgentCannotForceOutPledgedTokensUntilItCancelsTheLien() public {
    vm.startPrank(_agent);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.forcedTransfer(_alice, _quarantine, 600e18 + 1);
    _token.forcedTransfer(_alice, _quarantine, 600e18);

    vm.expectEmit(address(_liens));
    emit ILienAgent.LienCancelled(_one, 400e18, _agent);
    _liens.cancel(_one);
    _token.forcedTransfer(_alice, _quarantine, 400e18);
    vm.stopPrank();

    assertEq(_token.balanceOf(_quarantine), _HELD);
    assertEq(_liens.lienOf(_one).pledgor, address(0));
    assertEq(_liens.pledgedOf(address(_token), _alice), 0);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_NoLien.selector, _one));
    vm.prank(_lenderOne);
    _liens.seize(_one, 1);
  }

  function test_AHolderTheAgentFrozeCannotPledgeAgainBetweenTheCancelAndTheForcedTransfer() public {
    vm.prank(_guardian);
    _token.pause();
    _creds.setStatus(_alice, ICredentialRegistry.Status.BLOCKED);
    vm.startPrank(_agent);
    _restriction.setFrozen(address(_token), _alice, true);
    _token.setFrozenTokens(_alice, _HELD);
    _liens.cancel(_one);
    vm.stopPrank();

    // The holder's turn, between the agent's two transactions: to itself, to a lender, in one unit or in all.
    bytes memory _error = abi.encodeWithSelector(ILienAgent.LienAgent_CannotSend.selector, _alice);
    vm.startPrank(_alice);
    vm.expectRevert(_error);
    _liens.pledge(address(_token), _HELD, _alice);
    vm.expectRevert(_error);
    _liens.pledge(address(_token), 1, _lenderOne);
    vm.stopPrank();
    assertEq(_liens.pledgedOf(address(_token), _alice), 0);

    vm.prank(_agent);
    _token.forcedTransfer(_alice, _quarantine, _HELD / 2);
    vm.prank(_burner);
    _token.burn(_alice, _HELD / 2);
    assertEq(_token.balanceOf(_alice), 0);
    assertEq(_token.balanceOf(_quarantine), _HELD / 2);
  }

  function test_TheBurnerCannotBurnPledgedTokensUntilTheLienIsCancelled() public {
    vm.startPrank(_burner);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _token.burn(_alice, 600e18 + 1);
    _token.burn(_alice, 600e18);
    vm.stopPrank();
    vm.prank(_agent);
    _liens.cancel(_one);
    vm.prank(_burner);
    _token.burn(_alice, 400e18);
    assertEq(_token.totalSupply(), 0);
  }

  function test_NobodyButTheTokensAgentCancels() public {
    address[5] memory _callers = [_alice, _lenderOne, _stranger, _burner, address(this)];
    for (uint256 _i; _i < _callers.length; ++_i) {
      vm.expectRevert(_unauthorized(_callers[_i]));
      vm.prank(_callers[_i]);
      _liens.cancel(_one);
    }
    _assertLien(_one, _lenderOne, 400e18);
  }

  function test_AnotherTokensAgentDoesNotCancel() public {
    GatedToken _other = _newToken('gOTHER', _rules);
    address _otherAgent = makeAddr('otherAgent');
    _other.grantRole(_AGENT_ROLE, _otherAgent);
    vm.expectRevert(_unauthorized(_otherAgent));
    vm.prank(_otherAgent);
    _liens.cancel(_one);
  }

  function test_WhenTheTokenTakesTheRoleBackNothingIsSeizedAndTheHolderStaysBound() public {
    _token.revokeRole(_AGENT_ROLE, address(_liens));
    assertFalse(_liens.isEnforced(address(_token)));

    vm.expectRevert(
      abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(_liens), _AGENT_ROLE)
    );
    vm.prank(_lenderOne);
    _liens.seize(_one, 400e18);
    _assertLien(_one, _lenderOne, 400e18);

    vm.expectRevert(_notEnforced(address(_token)));
    _pledge(_lenderTwo, 1);
    vm.expectRevert(_notEnforced(address(_token)));
    vm.prank(_alice);
    _liens.increase(_one, 1);

    // The rule is still listed, so the holder is still bound.
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    vm.prank(_alice);
    _token.transfer(_bob, 600e18 + 1);

    _token.grantRole(_AGENT_ROLE, address(_liens));
    assertTrue(_liens.isEnforced(address(_token)));
    vm.prank(_lenderOne);
    _liens.seize(_one, 400e18);
    assertEq(_token.balanceOf(_lenderOne), 400e18);
  }

  function test_WhenTheTokenStopsListingTheRuleTheLienBindsNobody() public {
    IComplianceRule[] memory _without = new IComplianceRule[](2);
    (_without[0], _without[1]) = (_rule, _restriction);
    _hook.setRules(address(_token), _without);
    assertFalse(_liens.isEnforced(address(_token)));
    vm.expectRevert(_notEnforced(address(_token)));
    _pledge(_lenderTwo, 1);

    // The limit: with the rule gone the holder moves pledged tokens, and the books stay.
    vm.prank(_alice);
    _token.transfer(_bob, 900e18);
    assertEq(_liens.pledgedOf(address(_token), _alice), 400e18);
    assertEq(_token.balanceOf(_alice), 100e18);

    // Listed again, the holder moves nothing while its balance is below its pledged total, and the lender takes what
    // is there once it has released the part the balance no longer covers.
    _hook.setRules(address(_token), _rules);
    assertTrue(_liens.isEnforced(address(_token)));
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    vm.prank(_alice);
    _token.transfer(_bob, 1);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.ENCUMBERED));
    _liens.seize(_one, 100e18);
    _liens.release(_one, 300e18);
    _liens.seize(_one, 100e18);
    vm.stopPrank();
    assertEq(_token.balanceOf(_lenderOne), 100e18);
    assertEq(_token.balanceOf(_alice), 0);
  }
}

/// @notice Shares of a synchronous vault as collateral
contract LienAgent_VaultShares is LienAgentTest {
  Gated4626Vault internal _fund;
  MockAsset internal _asset;
  uint256 internal _shares;

  function setUp() public override {
    super.setUp();
    _asset = new MockAsset(6);
    address _impl = address(new Gated4626Vault());
    _registry.attest(_impl.codehash, IPolicyRegistry.AttestKind.IMPLEMENTATION, '');
    _fund = Gated4626Vault(
      _deployer.deploy(
        'gFUND',
        _impl,
        abi.encodeCall(
          Gated4626Vault.initialize,
          (
            IERC20(address(_asset)),
            'Fund',
            'gFUND',
            address(this),
            _guardian,
            address(_registry),
            address(_hook),
            _rules
          )
        ),
        address(_hook),
        _rules
      )
    );
    _rule.setPolicy(address(_fund), Quals.KYC, 0, 0, 1);
    _fund.grantRole(_AGENT_ROLE, address(_liens));
    _asset.mint(_alice, 1000e6);
    vm.startPrank(_alice);
    _asset.approve(address(_fund), type(uint256).max);
    _shares = _fund.deposit(1000e6, _alice);
    vm.stopPrank();
  }

  function test_PledgedSharesAreNotRedeemableAndTheLenderRedeemsWhatItSeizes() public {
    vm.prank(_alice);
    uint256 _lienId = _liens.pledge(address(_fund), _shares / 4, _lenderOne);
    uint256 _free = _shares - _shares / 4;

    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _fund.redeem(_free + 1, _alice, _alice);
    _fund.redeem(_free, _alice, _alice);
    vm.stopPrank();
    assertEq(_asset.balanceOf(_alice), 750e6);

    vm.startPrank(_lenderOne);
    _liens.seize(_lienId, _shares / 4);
    _fund.redeem(_shares / 4, _lenderOne, _lenderOne);
    vm.stopPrank();
    assertEq(_asset.balanceOf(_lenderOne), 250e6);
  }

  function test_TheLimit_MaxRedeemDoesNotKnowALien() public {
    vm.prank(_alice);
    _liens.pledge(address(_fund), _shares / 4, _lenderOne);
    // The vault counts pledged shares as redeemable, and redeeming that many is refused.
    uint256 _max = _fund.maxRedeem(_alice);
    assertEq(_max, _shares);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    vm.prank(_alice);
    _fund.redeem(_max, _alice, _alice);
  }
}

/// @notice Shares of an asynchronous vault as collateral: a pledged share cannot join a redemption request
contract LienAgent_AsyncVaultShares is LienAgentTest {
  bytes32 internal constant _SETTLER_ROLE = keccak256('SETTLER_ROLE');
  uint256 internal constant _PAID = 1000e6;

  Gated7540Vault internal _fund;
  MockAsset internal _asset;
  address internal _cash = makeAddr('cash');
  uint256 internal _shares;

  function setUp() public override {
    super.setUp();
    _asset = new MockAsset(6);
    address _impl = address(new Gated7540Vault());
    _registry.attest(_impl.codehash, IPolicyRegistry.AttestKind.IMPLEMENTATION, '');
    _fund = Gated7540Vault(
      _deployer.deploy(
        'gASYNC',
        _impl,
        abi.encodeCall(
          Gated7540Vault.initialize,
          (
            IERC20(address(_asset)),
            'Async fund',
            'gASYNC',
            address(this),
            _guardian,
            address(_registry),
            address(_hook),
            _rules
          )
        ),
        address(_hook),
        _rules
      )
    );
    _rule.setPolicy(address(_fund), Quals.KYC, 0, 0, 1);
    _fund.grantRole(_SETTLER_ROLE, address(this));
    _fund.grantRole(_AGENT_ROLE, address(_liens));
    vm.prank(_cash);
    _asset.approve(address(_fund), type(uint256).max);

    // Alice pays in, the period is dealt at par, and she claims her shares.
    _asset.mint(_alice, _PAID);
    vm.startPrank(_alice);
    _asset.approve(address(_fund), type(uint256).max);
    _fund.requestDeposit(_PAID, _alice, _alice);
    vm.stopPrank();
    _settle(0);
    vm.prank(_alice);
    _shares = _fund.deposit(_PAID, _alice, _alice);
  }

  function _settle(
    uint256 _nav
  ) internal {
    _fund.closePeriod();
    _fund.settlePeriod(_nav, 0, _cash, address(0), type(uint256).max);
  }

  function test_PledgedSharesCannotJoinARedemptionRequestAndTheLenderLeavesThroughItsOwn() public {
    vm.prank(_alice);
    uint256 _lienId = _liens.pledge(address(_fund), _shares / 4, _lenderOne);
    uint256 _free = _shares - _shares / 4;

    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    _fund.requestRedeem(_free + 1, _alice, _alice);
    _fund.requestRedeem(_free, _alice, _alice);
    vm.stopPrank();
    assertEq(_fund.balanceOf(_alice), _shares / 4);

    _settle(_PAID);
    vm.prank(_alice);
    uint256 _assets = _fund.redeem(_free, _alice, _alice);
    assertApproxEqAbs(_assets, 750e6, 1);

    vm.startPrank(_lenderOne);
    _liens.seize(_lienId, _shares / 4);
    _fund.requestRedeem(_shares / 4, _lenderOne, _lenderOne);
    vm.stopPrank();
    _settle(_PAID - _assets);
    vm.prank(_lenderOne);
    assertApproxEqAbs(_fund.redeem(_shares / 4, _lenderOne, _lenderOne), 250e6, 1);
  }

  function test_SharesInARedemptionRequestCannotBePledged() public {
    vm.startPrank(_alice);
    _fund.requestRedeem(_shares, _alice, _alice);
    vm.expectRevert(abi.encodeWithSelector(ILienAgent.LienAgent_ExceedsUnpledged.selector, _alice, 1, 0));
    _liens.pledge(address(_fund), 1, _lenderOne);
    vm.stopPrank();
  }

  function test_AnOperatorOfTheHolderCannotRequestPledgedShares() public {
    vm.startPrank(_alice);
    _fund.setOperator(_bob, true);
    _liens.pledge(address(_fund), _shares, _lenderOne);
    vm.stopPrank();
    vm.expectRevert(_rejected(Reasons.ENCUMBERED));
    vm.prank(_bob);
    _fund.requestRedeem(1, _alice, _alice);
  }
}

/// @notice A class of a fund with a full cap: the pledgor stays the holder the fund counts
contract LienAgent_FundClass is LienAgentTest {
  Fund internal _book;
  GatedToken internal _class;

  function setUp() public override {
    super.setUp();
    _book = new Fund(address(this), IPolicyRegistry(address(_registry)), address(0));
    FundHoldersRule _counting = new FundHoldersRule(_book);
    _registry.attest(address(_counting).codehash, IPolicyRegistry.AttestKind.RULE, '');
    _book.setRule(address(_counting));
    _book.setHolderCap(1);
    _rules.push(_counting);

    _class = _newToken('gCLASS', _rules);
    _class.grantRole(_AGENT_ROLE, address(_liens));
    _book.registerClass(address(_class));
    _class.mint(_alice, _HELD);
  }

  function test_APledgorStaysCountedSoItsSlotIsNotTaken() public {
    assertEq(_book.holderCount(), 1);
    vm.prank(_alice);
    uint256 _lienId = _liens.pledge(address(_class), _HELD, _lenderOne);
    assertEq(_book.holderCount(), 1);

    // The fund is full with the pledgor in it: nobody new comes in while its whole position is pledged.
    vm.expectRevert(_rejected(Reasons.MAX_HOLDERS));
    _class.mint(_bob, 1);

    // A seizure of part would add an investor to a full fund, and is refused as that transfer would be.
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.MAX_HOLDERS));
    _liens.seize(_lienId, _HELD - 1);
    // A seizure of the whole position replaces the pledgor with the lender.
    _liens.seize(_lienId, _HELD);
    vm.stopPrank();
    assertEq(_book.holderCount(), 1);
    assertEq(_class.balanceOf(_lenderOne), _HELD);
    assertEq(_class.balanceOf(_alice), 0);
  }
}

/// @notice A seizure on a token with a minimum position: the forced transfer's exemption from it opens nothing
contract LienAgent_MinPosition is LienAgentTest {
  uint256 internal constant _MIN = 100e18;

  MinPositionRule internal _minimum;
  GatedToken internal _sized;

  function setUp() public override {
    super.setUp();
    _minimum = new MinPositionRule();
    _registry.attest(address(_minimum).codehash, IPolicyRegistry.AttestKind.RULE, '');
    IComplianceRule[] memory _list = new IComplianceRule[](4);
    _list[0] = _rule;
    _list[1] = _minimum;
    _list[2] = _restriction;
    _list[3] = _liens.RULE();
    _sized = _newToken('gSIZED', _list);
    _sized.grantRole(_AGENT_ROLE, address(_liens));
    _minimum.setMinPosition(address(_sized), _MIN);
    _sized.mint(_alice, _HELD);
  }

  function _pledgeSized(
    uint256 _amount
  ) internal returns (uint256 _lienId) {
    vm.prank(_alice);
    _lienId = _liens.pledge(address(_sized), _amount, _lenderOne);
  }

  function test_ASeizureThatWouldLeaveThePledgorWithDustIsRefused() public {
    uint256 _lienId = _pledgeSized(_HELD - _MIN + 1);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.BELOW_MIN_POSITION));
    _liens.seize(_lienId, _HELD - _MIN + 1);
    assertEq(_sized.balanceOf(_alice), _HELD);
    assertEq(_liens.lienOf(_lienId).amount, _HELD - _MIN + 1);

    // One unit less leaves the pledgor exactly the minimum.
    _liens.seize(_lienId, _HELD - _MIN);
    vm.stopPrank();
    assertEq(_sized.balanceOf(_alice), _MIN);
    assertEq(_sized.balanceOf(_lenderOne), _HELD - _MIN);
    assertEq(_liens.pledgedOf(address(_sized), _alice), 1);
  }

  function test_ABeneficiaryThatHoldsNothingCannotSeizeLessThanTheMinimum() public {
    uint256 _lienId = _pledgeSized(_HELD);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.BELOW_MIN_POSITION));
    _liens.seize(_lienId, _MIN - 1);
    assertEq(_sized.balanceOf(_lenderOne), 0);
    _liens.seize(_lienId, _MIN);
    // It holds the minimum now, so a smaller amount lands.
    _liens.seize(_lienId, 1);
    vm.stopPrank();
    assertEq(_sized.balanceOf(_lenderOne), _MIN + 1);
  }

  function test_ASeizureOfThePledgorsWholeBalanceLeavesNoDust() public {
    uint256 _lienId = _pledgeSized(_HELD);
    vm.prank(_lenderOne);
    _liens.seize(_lienId, _HELD);
    assertEq(_sized.balanceOf(_alice), 0);
    assertEq(_sized.balanceOf(_lenderOne), _HELD);
  }

  function test_APledgeBelowTheMinimumIsTakenAndStaysWithThePledgor() public {
    uint256 _lienId = _pledgeSized(_MIN - 1);
    vm.expectRevert(_refused(Reasons.BELOW_MIN_POSITION));
    vm.prank(_lenderOne);
    _liens.seize(_lienId, _MIN - 1);
    // The pledgor moves the rest only down to the lien, and the minimum is the larger bound here.
    vm.startPrank(_alice);
    vm.expectRevert(_rejected(Reasons.BELOW_MIN_POSITION));
    _sized.transfer(_bob, _HELD - _MIN + 1);
    _sized.transfer(_bob, _HELD - _MIN);
    vm.stopPrank();
  }
}

/// @notice A stated limit: a token whose policy refuses every plain transfer takes a pledge that can never be seized
contract LienAgent_ExecutedOnly is LienAgentTest {
  function test_TheLimit_ATokenThatRefusesPlainTransfersTakesAPledgeNobodyCanSeize() public {
    ExecutedOnlyRule _executedOnly = new ExecutedOnlyRule();
    _registry.attest(address(_executedOnly).codehash, IPolicyRegistry.AttestKind.RULE, '');
    IComplianceRule[] memory _list = new IComplianceRule[](4);
    _list[0] = _rule;
    _list[1] = _restriction;
    _list[2] = _executedOnly;
    _list[3] = _liens.RULE();
    GatedToken _executed = _newToken('gEXEC', _list);
    _executed.grantRole(_AGENT_ROLE, address(_liens));
    _executed.mint(_alice, _HELD);

    assertTrue(_liens.isEnforced(address(_executed)));
    vm.prank(_alice);
    uint256 _lienId = _liens.pledge(address(_executed), 400e18, _lenderOne);
    vm.startPrank(_lenderOne);
    vm.expectRevert(_refused(Reasons.KIND_NOT_ALLOWED));
    _liens.seize(_lienId, 400e18);
    // The beneficiary can still free it, and the token's agent can still close it.
    _liens.release(_lienId, 100e18);
    vm.stopPrank();
    vm.prank(_agent);
    _liens.cancel(_lienId);
    assertEq(_liens.pledgedOf(address(_executed), _alice), 0);
    assertEq(_executed.balanceOf(_alice), _HELD);
  }
}

/// @notice The monitor's view: the first token whose liens bind nobody, and each token's pledged total
contract LienAgent_Monitor is LienAgentTest {
  IComplianceRule[] internal _withoutRule;

  function setUp() public override {
    super.setUp();
    _withoutRule.push(_rule);
    _withoutRule.push(_restriction);
  }

  function _oneToken(
    address _target
  ) internal pure returns (address[] memory _list) {
    _list = new address[](1);
    _list[0] = _target;
  }

  function _twoTokens(
    address _first,
    address _second
  ) internal pure returns (address[] memory _list) {
    _list = new address[](2);
    _list[0] = _first;
    _list[1] = _second;
  }

  function test_NoTokenIsReportedOnAFreshAgentOrWhileEveryTokenIsEnforced() public {
    address[] memory _list = _oneToken(address(_token));
    assertEq(_liens.firstUnenforcedToken(_list), address(0));
    assertEq(_liens.pledgedTotal(address(_token)), 0);
    _pledge(_lenderOne, 400e18);
    assertEq(_liens.firstUnenforcedToken(_list), address(0));
    assertEq(_liens.pledgedTotal(address(_token)), 400e18);
  }

  function test_ATokenThatDropsTheRuleIsReportedUntilItListsItAgain() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token));
    _hook.setRules(address(_token), _rules);
    assertEq(_liens.firstUnenforcedToken(_list), address(0));
  }

  function test_ATokenWhoseRoleTheGuardianTakesIsReportedUntilItIsGrantedAgain() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);
    vm.prank(_guardian);
    _token.revokeRole(_AGENT_ROLE, address(_liens));
    assertEq(_liens.firstUnenforcedToken(_list), address(_token));
    _token.grantRole(_AGENT_ROLE, address(_liens));
    assertEq(_liens.firstUnenforcedToken(_list), address(0));
  }

  function test_ATokenWhoseLiensAreAllClosedIsNotReported() public {
    address[] memory _list = _oneToken(address(_token));
    uint256 _one = _pledge(_lenderOne, 400e18);
    uint256 _two = _pledge(_lenderTwo, 100e18);
    _hook.setRules(address(_token), _withoutRule);

    vm.prank(_lenderOne);
    _liens.release(_one, 400e18);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'one lien left');
    vm.prank(_agent);
    _liens.cancel(_two);
    assertEq(_liens.firstUnenforcedToken(_list), address(0), 'none left');
    assertEq(_liens.pledgedTotal(address(_token)), 0);
  }

  function test_ASeizureThatEmptiesTheLastLienClearsTheReport() public {
    address[] memory _list = _oneToken(address(_token));
    uint256 _one = _pledge(_lenderOne, 400e18);
    _hook.setRules(address(_token), _withoutRule);
    // The agent still holds the role, so the lender can still take what its lien holds.
    vm.prank(_lenderOne);
    _liens.seize(_one, 400e18);
    assertEq(_liens.firstUnenforcedToken(_list), address(0));
    assertEq(_token.balanceOf(_lenderOne), 400e18);
  }

  function test_TheBrokenTokenIsNamedWhicheverIsFirst() public {
    GatedToken _second = _newToken('gNOTE', _rules);
    _second.grantRole(_AGENT_ROLE, address(_liens));
    _second.mint(_alice, _HELD);
    _pledge(_lenderOne, 400e18);
    vm.prank(_alice);
    _liens.pledge(address(_second), 300e18, _lenderTwo);
    address[] memory _list = _twoTokens(address(_token), address(_second));

    _hook.setRules(address(_second), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_list), address(_second), 'the second');
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'the first, first in the list');
    _hook.setRules(address(_token), _rules);
    assertEq(_liens.firstUnenforcedToken(_list), address(_second), 'the second again');
    _hook.setRules(address(_second), _rules);
    assertEq(_liens.firstUnenforcedToken(_list), address(0), 'neither');
  }

  function test_ATokenThatRevertsIsReportedAndNothingReverts() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);
    vm.mockCallRevert(address(_token), abi.encodeCall(IERC8473.policy, ()), 'broken');
    assertEq(_liens.firstUnenforcedToken(_list), address(_token));
  }

  function test_ThePledgedTotalFollowsEveryChange() public {
    _token.mint(_bob, _HELD);
    uint256 _one = _pledge(_lenderOne, 400e18);
    vm.prank(_bob);
    uint256 _two = _liens.pledge(address(_token), 200e18, _lenderTwo);
    assertEq(_liens.pledgedTotal(address(_token)), 600e18, 'two holders');

    vm.prank(_alice);
    _liens.increase(_one, 50e18);
    assertEq(_liens.pledgedTotal(address(_token)), 650e18, 'increase');
    vm.prank(_lenderOne);
    _liens.release(_one, 150e18);
    assertEq(_liens.pledgedTotal(address(_token)), 500e18, 'release');
    vm.prank(_lenderOne);
    _liens.seize(_one, 100e18);
    assertEq(_liens.pledgedTotal(address(_token)), 400e18, 'seize');
    vm.prank(_agent);
    _liens.cancel(_two);
    assertEq(_liens.pledgedTotal(address(_token)), 200e18, 'cancel');
    assertEq(_liens.pledgedTotal(address(_token)), _liens.pledgedOf(address(_token), _alice));
  }

  function test_TheListGivenDecidesTheOrder() public {
    GatedToken _second = _newToken('gNOTE', _rules);
    _second.grantRole(_AGENT_ROLE, address(_liens));
    _second.mint(_alice, _HELD);
    _pledge(_lenderOne, 400e18);
    vm.prank(_alice);
    _liens.pledge(address(_second), 300e18, _lenderTwo);
    _hook.setRules(address(_token), _withoutRule);
    _hook.setRules(address(_second), _withoutRule);

    address[] memory _reversed = _twoTokens(address(_second), address(_token));
    assertEq(_liens.firstUnenforcedToken(_reversed), address(_second), 'the second, first in this list');
    assertEq(_liens.firstUnenforcedToken(new address[](0)), address(0), 'an empty list');
  }

  function test_AnEmptyListReturnsZeroEvenWithAnUnenforcedOpenLien() public {
    _pledge(_lenderOne, 400e18);
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(new address[](0)), address(0));
    assertEq(_liens.firstUnenforcedToken(_oneToken(address(_token))), address(_token));
  }

  function test_ATokenLeftOutOfTheListIsNotReported() public {
    _pledge(_lenderOne, 400e18);
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_oneToken(address(_bob))), address(0));
  }

  function test_ATokenInTheListWithNoLienIsNotReported() public {
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_oneToken(address(_token))), address(0));
  }

  function test_AFakeTokenSomeoneElsePledgedOnCannotHideTheIssuersToken() public {
    // Anyone can open a lien on a token of its own making, and then make that token stop answering or drop enforcement.
    ReenteringLienToken _fake = new ReenteringLienToken(_liens);
    assertTrue(_liens.isEnforced(address(_fake)), 'fake is enforced at pledge');
    vm.prank(_bob);
    _liens.pledge(address(_fake), 1, _lenderTwo);
    _fake.dropEnforcement();
    assertFalse(_liens.isEnforced(address(_fake)), 'fake dropped enforcement');

    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);
    assertEq(_liens.firstUnenforcedToken(_list), address(0), 'the issuer is enforced');
    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'and its broken token is named');
  }

  function testFuzz_PledgedTotalFollowsPledgeIncreaseReleaseSeizeAndCancel(
    uint256 _alicePledge,
    uint256 _bobPledge,
    uint256 _increaseAmt,
    uint256 _releaseAmt,
    uint256 _seizeAmt
  ) public {
    _token.mint(_bob, _HELD);
    _alicePledge = bound(_alicePledge, 1, _HELD - 2);
    _bobPledge = bound(_bobPledge, 1, _HELD);

    vm.prank(_alice);
    uint256 _one = _liens.pledge(address(_token), _alicePledge, _lenderOne);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after alice pledge'
    );

    vm.prank(_bob);
    uint256 _two = _liens.pledge(address(_token), _bobPledge, _lenderTwo);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after bob pledge'
    );

    _increaseAmt = bound(_increaseAmt, 1, _HELD - _alicePledge);
    vm.prank(_alice);
    _liens.increase(_one, _increaseAmt);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after increase'
    );

    uint256 _afterIncrease = _alicePledge + _increaseAmt;
    _releaseAmt = bound(_releaseAmt, 1, _afterIncrease - 1);
    vm.prank(_lenderOne);
    _liens.release(_one, _releaseAmt);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after release'
    );

    _seizeAmt = bound(_seizeAmt, 1, _afterIncrease - _releaseAmt);
    vm.prank(_lenderOne);
    _liens.seize(_one, _seizeAmt);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after seize'
    );

    vm.prank(_agent);
    _liens.cancel(_two);
    assertEq(
      _liens.pledgedTotal(address(_token)),
      _liens.pledgedOf(address(_token), _alice) + _liens.pledgedOf(address(_token), _bob),
      'after cancel'
    );
  }

  function test_AZeroCodeHookReportsTokenWithoutReverting() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);

    vm.mockCall(address(_token), abi.encodeCall(IERC8473.policy, ()), abi.encode(address(0)));
    assertFalse(_liens.isEnforced(address(_token)), 'zero address hook');
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'reported for zero hook');

    vm.mockCall(address(_token), abi.encodeCall(IERC8473.policy, ()), abi.encode(_bob));
    assertFalse(_liens.isEnforced(address(_token)), 'eoa hook');
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'reported for eoa hook');
  }

  function test_ACodeClearedTokenReportsWithoutReverting() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);
    vm.etch(address(_token), '');
    assertFalse(_liens.isEnforced(address(_token)));
    assertEq(_liens.firstUnenforcedToken(_list), address(_token));
  }

  function test_RevertingHasRoleOrRulesReportsTokenWithoutReverting() public {
    address[] memory _list = _oneToken(address(_token));
    _pledge(_lenderOne, 400e18);

    vm.mockCallRevert(address(_token), abi.encodeCall(IAccessControl.hasRole, (_AGENT_ROLE, address(_liens))), 'role');
    assertFalse(_liens.isEnforced(address(_token)), 'hasRole revert');
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'reported on hasRole revert');

    vm.clearMockedCalls();
    assertTrue(_liens.isEnforced(address(_token)));
    assertEq(_liens.firstUnenforcedToken(_list), address(0));

    vm.mockCallRevert(address(_hook), abi.encodeCall(IComplianceHook.rules, (address(_token))), 'rules');
    assertFalse(_liens.isEnforced(address(_token)), 'rules revert');
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'reported on rules revert');
  }

  function test_DuplicateTokensInListReturnExpectedAnswer() public {
    GatedToken _second = _newToken('gNOTE', _rules);
    _second.grantRole(_AGENT_ROLE, address(_liens));
    _second.mint(_alice, _HELD);
    _pledge(_lenderOne, 400e18);
    vm.prank(_alice);
    _liens.pledge(address(_second), 300e18, _lenderTwo);

    address[] memory _dupSame = _twoTokens(address(_token), address(_token));
    address[] memory _dupMixed = new address[](3);
    (_dupMixed[0], _dupMixed[1], _dupMixed[2]) = (address(_token), address(_second), address(_token));

    assertEq(_liens.firstUnenforcedToken(_dupSame), address(0), 'enforced duplicate');
    assertEq(_liens.firstUnenforcedToken(_dupMixed), address(0), 'enforced mixed');

    _hook.setRules(address(_second), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_dupMixed), address(_second), 'broken in middle');

    _hook.setRules(address(_token), _withoutRule);
    assertEq(_liens.firstUnenforcedToken(_dupSame), address(_token), 'broken duplicate');
    assertEq(_liens.firstUnenforcedToken(_dupMixed), address(_token), 'first broken wins');
  }

  function test_StaticcallViewAndStateWritingTokenOrHook() public {
    WritingMonitorTarget _target = new WritingMonitorTarget(_liens);
    vm.prank(_bob);
    _liens.pledge(address(_target), 1, _lenderTwo);

    address[] memory _list = _oneToken(address(_target));
    (bool _okEnforced, bytes memory _dataEnforced) =
      address(_liens).staticcall(abi.encodeCall(ILienAgent.isEnforced, (address(_target))));
    assertTrue(_okEnforced, 'isEnforced staticcall ok');
    assertTrue(abi.decode(_dataEnforced, (bool)), 'target enforced');

    (bool _okMonitor, bytes memory _dataMonitor) =
      address(_liens).staticcall(abi.encodeCall(ILienAgent.firstUnenforcedToken, (_list)));
    assertTrue(_okMonitor, 'firstUnenforcedToken staticcall ok');
    assertEq(abi.decode(_dataMonitor, (address)), address(0), 'none broken');

    _target.setWriteFlags(true, false);
    assertFalse(_liens.isEnforced(address(_target)), 'policy write caught');
    assertEq(_liens.firstUnenforcedToken(_list), address(_target), 'reported on policy write');
    assertEq(_target.writes(), 0, 'policy write reverted');

    _target.setWriteFlags(false, true);
    (_okEnforced, _dataEnforced) = address(_liens).staticcall(abi.encodeCall(ILienAgent.isEnforced, (address(_target))));
    assertTrue(_okEnforced, 'isEnforced staticcall ok on rules write');
    assertFalse(abi.decode(_dataEnforced, (bool)), 'rules write caught');

    (_okMonitor, _dataMonitor) = address(_liens).staticcall(abi.encodeCall(ILienAgent.firstUnenforcedToken, (_list)));
    assertTrue(_okMonitor, 'firstUnenforcedToken staticcall ok on rules write');
    assertEq(abi.decode(_dataMonitor, (address)), address(_target), 'reported on rules write');
    assertEq(_target.writes(), 0, 'rules write reverted');
  }

  function test_PartialReleaseAndSeizeKeepReportingUntilFinalUnit() public {
    address[] memory _list = _oneToken(address(_token));
    uint256 _one = _pledge(_lenderOne, 400e18);
    _hook.setRules(address(_token), _withoutRule);

    vm.prank(_lenderOne);
    _liens.release(_one, 150e18);
    assertEq(_liens.pledgedTotal(address(_token)), 250e18);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'after partial release');

    vm.prank(_lenderOne);
    _liens.seize(_one, 250e18 - 1);
    assertEq(_liens.pledgedTotal(address(_token)), 1);
    assertEq(_liens.firstUnenforcedToken(_list), address(_token), 'one unit left');

    vm.prank(_lenderOne);
    _liens.release(_one, 1);
    assertEq(_liens.pledgedTotal(address(_token)), 0);
    assertEq(_liens.firstUnenforcedToken(_list), address(0), 'cleared on final unit');
  }
}

/// @notice Calls the lien agent and the token at random, as three holders, the token's agent and its burner
/// @dev Every call is tried and may be refused: the handler offers amounts one above what is allowed, and ids one past
///      the last. `executed` counts the calls that went through, and the test's `afterInvariant` asserts that each
///      kind did in every run, so a change that turned one into a silent no-op would fail
contract LienAgentHandler is Test {
  LienAgent internal immutable _LIENS;
  GatedToken internal immutable _TOKEN;
  address internal immutable _AGENT;
  address internal immutable _BURNER;
  address[3] internal _actors;
  uint256 public burned;
  mapping(bytes32 _action => uint256 _count) public executed;

  constructor(
    LienAgent _liens,
    GatedToken _token,
    address _agent,
    address _burner,
    address[3] memory _allActors
  ) {
    _LIENS = _liens;
    _TOKEN = _token;
    _AGENT = _agent;
    _BURNER = _burner;
    _actors = _allActors;
  }

  function pledge(
    uint256 _who,
    uint256 _to,
    uint256 _amount
  ) external {
    address _pledgor = _actors[_who % 3];
    _amount = bound(_amount, 0, _unpledged(_pledgor) + 1);
    vm.prank(_pledgor);
    try _LIENS.pledge(address(_TOKEN), _amount, _actors[_to % 3]) {
      ++executed['pledge'];
    } catch {}
  }

  function increase(
    uint256 _seed,
    uint256 _amount
  ) external {
    (uint256 _lienId, ILienAgent.Lien memory _lien) = _lienAt(_seed);
    _amount = bound(_amount, 0, _unpledged(_lien.pledgor) + 1);
    vm.prank(_lien.pledgor);
    try _LIENS.increase(_lienId, _amount) {
      ++executed['increase'];
    } catch {}
  }

  function release(
    uint256 _seed,
    uint256 _amount
  ) external {
    (uint256 _lienId, ILienAgent.Lien memory _lien) = _lienAt(_seed);
    _amount = bound(_amount, 0, _lien.amount + 1);
    vm.prank(_lien.beneficiary);
    try _LIENS.release(_lienId, _amount) {
      ++executed['release'];
    } catch {}
  }

  function seize(
    uint256 _seed,
    uint256 _amount
  ) external {
    (uint256 _lienId, ILienAgent.Lien memory _lien) = _lienAt(_seed);
    _amount = bound(_amount, 0, _lien.amount + 1);
    vm.prank(_lien.beneficiary);
    try _LIENS.seize(_lienId, _amount) {
      ++executed['seize'];
    } catch {}
  }

  function assign(
    uint256 _seed,
    uint256 _to
  ) external {
    (uint256 _lienId, ILienAgent.Lien memory _lien) = _lienAt(_seed);
    vm.prank(_lien.beneficiary);
    try _LIENS.assign(_lienId, _actors[_to % 3]) {
      ++executed['assign'];
    } catch {}
  }

  function cancel(
    uint256 _seed
  ) external {
    (uint256 _lienId,) = _lienAt(_seed);
    vm.prank(_AGENT);
    try _LIENS.cancel(_lienId) {
      ++executed['cancel'];
    } catch {}
  }

  /// @notice A holder tries to move any part of its balance, pledged or not
  function transfer(
    uint256 _who,
    uint256 _to,
    uint256 _amount
  ) external {
    address _holder = _actors[_who % 3];
    _amount = bound(_amount, 0, _TOKEN.balanceOf(_holder));
    vm.prank(_holder);
    try _TOKEN.transfer(_actors[_to % 3], _amount) {
      ++executed['transfer'];
    } catch {}
  }

  /// @notice The token's agent tries to force any part of a holder's balance to another
  function force(
    uint256 _who,
    uint256 _to,
    uint256 _amount
  ) external {
    address _holder = _actors[_who % 3];
    _amount = bound(_amount, 0, _TOKEN.balanceOf(_holder));
    vm.prank(_AGENT);
    try _TOKEN.forcedTransfer(_holder, _actors[_to % 3], _amount) {
      ++executed['force'];
    } catch {}
  }

  /// @notice The token's burner tries to burn any part of a holder's balance
  function burn(
    uint256 _who,
    uint256 _amount
  ) external {
    address _holder = _actors[_who % 3];
    _amount = bound(_amount, 0, _TOKEN.balanceOf(_holder));
    vm.prank(_BURNER);
    try _TOKEN.burn(_holder, _amount) {
      burned += _amount;
      ++executed['burn'];
    } catch {}
  }

  function _unpledged(
    address _holder
  ) internal view returns (uint256 _amount) {
    _amount = _TOKEN.balanceOf(_holder) - _LIENS.pledgedOf(address(_TOKEN), _holder);
  }

  /// @dev Read before any prank: a view call would consume it, and the call under test would come from the handler
  function _lienAt(
    uint256 _seed
  ) internal view returns (uint256 _lienId, ILienAgent.Lien memory _lien) {
    _lienId = bound(_seed, 0, _LIENS.lienCount() + 1);
    _lien = _LIENS.lienOf(_lienId);
  }
}

contract LienAgent_Invariant is LienAgentTest {
  address[3] internal _actors;
  LienAgentHandler internal _handler;

  function setUp() public override {
    super.setUp();
    _actors = [_alice, _lenderOne, _lenderTwo];
    _token.mint(_lenderOne, _HELD);
    _token.mint(_lenderTwo, _HELD);
    _handler = new LienAgentHandler(_liens, _token, _agent, _burner, _actors);
    targetContract(address(_handler));
  }

  function invariant_EveryHolderKeepsWhatItPledgedAndTheBooksAgree() public view {
    uint256[3] memory _perPledgor;
    for (uint256 _id = 1; _id <= _liens.lienCount(); ++_id) {
      ILienAgent.Lien memory _lien = _liens.lienOf(_id);
      // A closed lien reads all zero; an open one holds something and names this token.
      if (_lien.pledgor == address(0)) {
        assertEq(_lien.amount, 0);
        continue;
      }
      assertGt(_lien.amount, 0);
      assertEq(_lien.token, address(_token));
      for (uint256 _i; _i < 3; ++_i) {
        if (_lien.pledgor == _actors[_i]) _perPledgor[_i] += _lien.amount;
      }
    }
    uint256 _held;
    uint256 _total;
    for (uint256 _i; _i < 3; ++_i) {
      _total += _perPledgor[_i];
      assertEq(_liens.pledgedOf(address(_token), _actors[_i]), _perPledgor[_i], 'the total is the sum of the liens');
      assertGe(_token.balanceOf(_actors[_i]), _perPledgor[_i], 'the balance covers the pledged total');
      _held += _token.balanceOf(_actors[_i]);
    }
    assertEq(_liens.pledgedTotal(address(_token)), _total, 'the token total is the sum of the holders');
    address[] memory _list = new address[](1);
    _list[0] = address(_token);
    assertEq(_liens.firstUnenforcedToken(_list), address(0), 'the token stays enforced');
    assertEq(_token.balanceOf(address(_liens)), 0);
    assertEq(_held, 3 * _HELD - _handler.burned());
    assertEq(_token.totalSupply(), 3 * _HELD - _handler.burned());
  }

  /// @dev Non-vacuity: every kind of call must go through at least once in every run
  function afterInvariant() external view {
    string[9] memory _actions =
      ['pledge', 'increase', 'release', 'seize', 'assign', 'cancel', 'transfer', 'force', 'burn'];
    for (uint256 _i; _i < _actions.length; ++_i) {
      assertGt(_handler.executed(bytes32(bytes(_actions[_i]))), 0, _actions[_i]);
    }
  }
}
