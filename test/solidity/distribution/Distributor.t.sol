// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {ERC20} from '@openzeppelin/contracts/token/ERC20/ERC20.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Hashes} from '@openzeppelin/contracts/utils/cryptography/Hashes.sol';

import {IDistributor} from 'interfaces/IDistributor.sol';
import {IERC7943Fungible} from 'interfaces/IERC7943Fungible.sol';

import {Distributor} from 'contracts/distribution/Distributor.sol';
import {Helpers} from 'test/mocks/Helpers.sol';
import {MockAsset} from 'test/mocks/MockAsset.sol';

contract DistributorTest is Helpers {
  bytes32 internal constant _MAKER_ROLE = keccak256('DISTRIBUTION_MAKER_ROLE');
  bytes32 internal constant _CHECKER_ROLE = keccak256('CHECKER_ROLE');
  uint256 internal constant _ALICE_SHARE = 300;
  uint256 internal constant _BOB_SHARE = 700;
  uint256 internal constant _TOTAL = _ALICE_SHARE + _BOB_SHARE;
  uint64 internal constant _EXPIRY = 2_000_000_000;

  Distributor internal _distributor;
  MockAsset internal _asset;
  address internal _token;
  address internal _maker = makeAddr('maker');
  address internal _checker = makeAddr('checker');
  address internal _funder = makeAddr('funder');
  address internal _alice = makeAddr('alice');
  address internal _bob = makeAddr('bob');
  address internal _stranger = makeAddr('stranger');
  bytes32 internal _root;

  function setUp() public virtual {
    vm.warp(1_900_000_000);
    _token = _mockContract('token');
    vm.mockCall(_token, abi.encodeWithSelector(IAccessControl.hasRole.selector), abi.encode(false));
    _grant(_MAKER_ROLE, _maker);
    _grant(_CHECKER_ROLE, _checker);
    _canReceive(_alice, true);
    _canReceive(_bob, true);
    _distributor = new Distributor(_token);
    _asset = new MockAsset(6);
    _asset.mint(_funder, 10 * _TOTAL);
    vm.prank(_funder);
    _asset.approve(address(_distributor), type(uint256).max);
    _root = Hashes.commutativeKeccak256(_leaf(_alice, _ALICE_SHARE), _leaf(_bob, _BOB_SHARE));
  }

  function _grant(
    bytes32 _role,
    address _who
  ) internal {
    vm.mockCall(_token, abi.encodeCall(IAccessControl.hasRole, (_role, _who)), abi.encode(true));
  }

  function _canReceive(
    address _who,
    bool _can
  ) internal {
    vm.mockCall(_token, abi.encodeCall(IERC7943Fungible.canReceive, (_who)), abi.encode(_can));
  }

  function _leaf(
    address _holder,
    uint256 _amount
  ) internal pure returns (bytes32 _hash) {
    _hash = keccak256(bytes.concat(keccak256(abi.encode(_holder, _amount))));
  }

  function _proof(
    bytes32 _sibling
  ) internal pure returns (bytes32[] memory _path) {
    _path = new bytes32[](1);
    _path[0] = _sibling;
  }

  function _proposed() internal returns (uint256 _id) {
    vm.prank(_maker);
    _id = _distributor.propose(_root, IERC20(address(_asset)), _TOTAL, _EXPIRY, _funder);
  }

  function _approved() internal returns (uint256 _id) {
    _id = _proposed();
    vm.prank(_checker);
    _distributor.approve(_id);
  }

  function _unauthorized(
    address _caller
  ) internal pure returns (bytes memory _data) {
    _data = abi.encodeWithSelector(IDistributor.Distributor_Unauthorized.selector, _caller);
  }
}

contract Distributor_Propose is DistributorTest {
  function test_WithNoToken_ItReverts() external {
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    new Distributor(address(0));
  }

  function testFuzz_OnlyTheMakerProposes(
    address _caller
  ) external {
    if (_caller == _maker) _caller = _stranger;
    vm.expectRevert(_unauthorized(_caller));
    vm.prank(_caller);
    _distributor.propose(_root, IERC20(address(_asset)), _TOTAL, _EXPIRY, _funder);
  }

  function test_ItRecordsAndEmits() external {
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionProposed(1, _root, IERC20(address(_asset)), _TOTAL, _EXPIRY, _funder);
    uint256 _id = _proposed();
    assertEq(_id, 1);
    IDistributor.Distribution memory _d = _distributor.distributionOf(_id);
    assertEq(_d.root, _root);
    assertEq(address(_d.asset), address(_asset));
    assertEq(_d.total, _TOTAL);
    assertEq(_d.expiry, _EXPIRY);
    assertEq(_d.maker, _maker);
    assertEq(_d.funder, _funder);
    assertFalse(_d.approved);
    assertEq(_proposed(), 2);
  }

  function test_EachValueMustBeThere() external {
    vm.startPrank(_maker);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.propose(bytes32(0), IERC20(address(_asset)), _TOTAL, _EXPIRY, _funder);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.propose(_root, IERC20(address(0)), _TOTAL, _EXPIRY, _funder);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.propose(_root, IERC20(address(_asset)), 0, _EXPIRY, _funder);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.propose(_root, IERC20(address(_asset)), _TOTAL, _EXPIRY, address(0));
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.propose(_root, IERC20(address(_asset)), _TOTAL, uint64(block.timestamp), _funder);
    vm.stopPrank();
  }
}

contract Distributor_Approve is DistributorTest {
  function testFuzz_OnlyTheCheckerApproves(
    address _caller
  ) external {
    if (_caller == _checker) _caller = _stranger;
    uint256 _id = _proposed();
    vm.expectRevert(_unauthorized(_caller));
    vm.prank(_caller);
    _distributor.approve(_id);
  }

  function test_TheMakerCannotApproveItsOwn() external {
    _grant(_CHECKER_ROLE, _maker);
    uint256 _id = _proposed();
    vm.expectRevert(IDistributor.Distributor_SelfApproval.selector);
    vm.prank(_maker);
    _distributor.approve(_id);
  }

  function test_ItPullsTheFundingAndEmits() external {
    uint256 _id = _proposed();
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionApproved(_id, _checker);
    vm.prank(_checker);
    _distributor.approve(_id);
    assertEq(_asset.balanceOf(address(_distributor)), _TOTAL);
    assertTrue(_distributor.distributionOf(_id).approved);
  }

  function test_ApprovingTwiceReverts() external {
    uint256 _id = _approved();
    vm.expectRevert(IDistributor.Distributor_AlreadyApproved.selector);
    vm.prank(_checker);
    _distributor.approve(_id);
  }

  function test_ApprovingNothingReverts() external {
    vm.expectRevert(IDistributor.Distributor_NotApproved.selector);
    vm.prank(_checker);
    _distributor.approve(99);
  }

  function test_AfterTheExpiryNothingIsApproved() external {
    uint256 _id = _proposed();
    vm.warp(_distributor.distributionOf(_id).expiry + 1);
    vm.expectRevert(IDistributor.Distributor_Expired.selector);
    vm.prank(_checker);
    _distributor.approve(_id);
    assertEq(_asset.balanceOf(address(_distributor)), 0, 'no funding pulled');
  }

  function test_AtTheExpiryItCanStillBeApproved() external {
    uint256 _id = _proposed();
    vm.warp(_distributor.distributionOf(_id).expiry);
    vm.prank(_checker);
    _distributor.approve(_id);
    assertTrue(_distributor.distributionOf(_id).approved);
  }

  function test_AFunderShortOfMoneyStopsTheApproval() external {
    uint256 _id = _proposed();
    vm.prank(_funder);
    _asset.approve(address(_distributor), 0);
    vm.expectRevert();
    vm.prank(_checker);
    _distributor.approve(_id);
    assertFalse(_distributor.distributionOf(_id).approved);
  }
}

contract Distributor_Claim is DistributorTest {
  uint256 internal _id;

  function setUp() public override {
    super.setUp();
    _id = _approved();
  }

  function testFuzz_AnyoneSubmitsAndTheMoneyGoesToTheHolder(
    address _caller
  ) external {
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimed(_id, _alice, _ALICE_SHARE);
    vm.prank(_caller);
    _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE);
    assertTrue(_distributor.hasClaimed(_id, _alice));
    assertEq(_distributor.distributionOf(_id).claimed, _ALICE_SHARE);
  }

  function test_AProofForTheWrongHolderIsRefused() external {
    _canReceive(_stranger, true);
    vm.expectRevert(IDistributor.Distributor_BadProof.selector);
    _distributor.claim(_id, _stranger, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
  }

  function test_AProofForAnotherAmountIsRefused() external {
    vm.expectRevert(IDistributor.Distributor_BadProof.selector);
    _distributor.claim(_id, _alice, _ALICE_SHARE + 1, _proof(_leaf(_bob, _BOB_SHARE)));
  }

  function test_ADoubleClaimIsRefused() external {
    bytes32[] memory _path = _proof(_leaf(_bob, _BOB_SHARE));
    _distributor.claim(_id, _alice, _ALICE_SHARE, _path);
    vm.expectRevert(IDistributor.Distributor_AlreadyClaimed.selector);
    _distributor.claim(_id, _alice, _ALICE_SHARE, _path);
  }

  function test_AHolderWhoMayNotReceiveCannotClaim() external {
    _canReceive(_alice, false);
    bytes32[] memory _path = _proof(_leaf(_bob, _BOB_SHARE));
    vm.expectRevert(abi.encodeWithSelector(IDistributor.Distributor_HolderMayNotReceive.selector, _alice));
    _distributor.claim(_id, _alice, _ALICE_SHARE, _path);

    _canReceive(_alice, true);
    _distributor.claim(_id, _alice, _ALICE_SHARE, _path);
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE);
  }

  function test_AtTheExpiryAClaimPassesAndAfterItIsRefused() external {
    bytes32[] memory _path = _proof(_leaf(_bob, _BOB_SHARE));
    vm.warp(_EXPIRY);
    _distributor.claim(_id, _alice, _ALICE_SHARE, _path);
    vm.warp(uint256(_EXPIRY) + 1);
    vm.expectRevert(IDistributor.Distributor_Expired.selector);
    _distributor.claim(_id, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
  }

  function test_BeforeApprovalNobodyClaims() external {
    uint256 _pending = _proposed();
    vm.expectRevert(IDistributor.Distributor_NotApproved.selector);
    _distributor.claim(_pending, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
  }

  /// @dev A list that sums above the funding pays first come, first served, and never touches another distribution's money
  function test_ClaimsCannotPassTheFunding() external {
    vm.prank(_maker);
    uint256 _short = _distributor.propose(_root, IERC20(address(_asset)), _ALICE_SHARE, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_short);
    assertEq(_asset.balanceOf(address(_distributor)), _TOTAL + _ALICE_SHARE);

    vm.expectRevert(IDistributor.Distributor_OverFunding.selector);
    _distributor.claim(_short, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
    _distributor.claim(_short, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertEq(_distributor.distributionOf(_short).claimed, _ALICE_SHARE);
  }

  function testFuzz_ClaimedNeverPassesTotal(
    bool _aliceFirst
  ) external {
    if (_aliceFirst) _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    _distributor.claim(_id, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
    if (!_aliceFirst) _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertEq(_distributor.distributionOf(_id).claimed, _TOTAL);
    assertEq(_asset.balanceOf(address(_distributor)), 0);
  }
}

/// @notice An asset that refuses to pay the addresses it is told to, as a gated cash token refuses an account
contract DistributorRefusingAsset is ERC20 {
  mapping(address _account => bool _refused) public refused;

  constructor() ERC20('Refusing', 'RFS') {}

  function mint(
    address _to,
    uint256 _amount
  ) external {
    _mint(_to, _amount);
  }

  function refuse(
    address _account,
    bool _isRefused
  ) external {
    refused[_account] = _isRefused;
  }

  function _update(
    address _from,
    address _to,
    uint256 _value
  ) internal override {
    require(!refused[_to], 'refused');
    super._update(_from, _to, _value);
  }
}

contract Distributor_ClaimBatch is DistributorTest {
  uint256 internal _id;

  function setUp() public virtual override {
    super.setUp();
    _id = _approved();
  }

  /// @dev The two holders of the fixture's tree, in order
  function _rows()
    internal
    view
    returns (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs)
  {
    _holders = new address[](2);
    _amounts = new uint256[](2);
    _proofs = new bytes32[][](2);
    (_holders[0], _amounts[0], _proofs[0]) = (_alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    (_holders[1], _amounts[1], _proofs[1]) = (_bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
  }

  function _batch() internal returns (uint256 _paid) {
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    vm.prank(_stranger);
    _paid = _distributor.claimBatch(_id, _holders, _amounts, _proofs);
  }

  function test_AnyoneSubmitsAndEachHolderIsPaid() external {
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimed(_id, _alice, _ALICE_SHARE);
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimed(_id, _bob, _BOB_SHARE);
    assertEq(_batch(), 2);
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE);
    assertEq(_asset.balanceOf(_bob), _BOB_SHARE);
    assertEq(_asset.balanceOf(_stranger), 0);
    assertTrue(_distributor.hasClaimed(_id, _alice));
    assertEq(_distributor.distributionOf(_id).claimed, _TOTAL);
  }

  function test_AHolderAlreadyPaidIsPassedOverAndTheOthersArePaid() external {
    _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimSkipped(_id, _alice, IDistributor.ClaimSkip.ALREADY_CLAIMED);
    assertEq(_batch(), 1);
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE, 'paid once');
    assertEq(_asset.balanceOf(_bob), _BOB_SHARE);
  }

  function test_AHolderWhoMayNotReceiveTheTokenIsPassedOverAndCanClaimLater() external {
    _canReceive(_alice, false);
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimSkipped(_id, _alice, IDistributor.ClaimSkip.MAY_NOT_RECEIVE);
    assertEq(_batch(), 1);
    assertEq(_asset.balanceOf(_bob), _BOB_SHARE);
    assertFalse(_distributor.hasClaimed(_id, _alice));

    _canReceive(_alice, true);
    assertEq(_batch(), 1);
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE);
  }

  /// @dev The money is another token than the one asked about. When that token refuses one holder, the others are
  ///      still paid, and the refused share stays unclaimed and in the funding
  function test_AHolderTheAssetRefusesIsPassedOverAndCanClaimLater() external {
    DistributorRefusingAsset _cash = new DistributorRefusingAsset();
    _cash.mint(_funder, _TOTAL);
    vm.prank(_funder);
    _cash.approve(address(_distributor), _TOTAL);
    vm.prank(_maker);
    _id = _distributor.propose(_root, IERC20(address(_cash)), _TOTAL, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_id);
    _cash.refuse(_alice, true);

    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimSkipped(_id, _alice, IDistributor.ClaimSkip.PAYMENT_FAILED);
    assertEq(_batch(), 1);
    assertEq(_cash.balanceOf(_bob), _BOB_SHARE);
    assertFalse(_distributor.hasClaimed(_id, _alice));
    assertEq(_distributor.distributionOf(_id).claimed, _BOB_SHARE);
    assertEq(_cash.balanceOf(address(_distributor)), _ALICE_SHARE);

    _cash.refuse(_alice, false);
    assertEq(_batch(), 1);
    assertEq(_cash.balanceOf(_alice), _ALICE_SHARE);
  }

  function test_AHolderNamedTwiceIsPaidOnce() external {
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    (_holders[1], _amounts[1], _proofs[1]) = (_holders[0], _amounts[0], _proofs[0]);
    assertEq(_distributor.claimBatch(_id, _holders, _amounts, _proofs), 1);
    assertEq(_asset.balanceOf(_alice), _ALICE_SHARE);
  }

  /// @dev The caller's own errors stop the whole batch
  function test_ABadProofRevertsTheWholeBatch() external {
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    _amounts[1] = _BOB_SHARE + 1;
    vm.expectRevert(IDistributor.Distributor_BadProof.selector);
    _distributor.claimBatch(_id, _holders, _amounts, _proofs);
    assertEq(_asset.balanceOf(_alice), 0);
  }

  function test_ArraysOfDifferentLengthsRevert() external {
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.claimBatch(_id, _holders, new uint256[](1), _proofs);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    _distributor.claimBatch(_id, _holders, _amounts, new bytes32[][](3));
  }

  function test_BeforeApprovalAndAfterTheExpiryItReverts() external {
    uint256 _pending = _proposed();
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    vm.expectRevert(IDistributor.Distributor_NotApproved.selector);
    _distributor.claimBatch(_pending, _holders, _amounts, _proofs);
    vm.warp(uint256(_EXPIRY) + 1);
    vm.expectRevert(IDistributor.Distributor_Expired.selector);
    _distributor.claimBatch(_id, _holders, _amounts, _proofs);
  }

  /// @dev A root that promises more than the funding cannot pay past it, in a batch as in single claims
  function test_ARowAboveWhatIsLeftRevertsTheBatch() external {
    vm.prank(_maker);
    uint256 _short = _distributor.propose(_root, IERC20(address(_asset)), _TOTAL - 1, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_short);
    (address[] memory _holders, uint256[] memory _amounts, bytes32[][] memory _proofs) = _rows();
    vm.expectRevert(IDistributor.Distributor_OverFunding.selector);
    _distributor.claimBatch(_short, _holders, _amounts, _proofs);
  }

  function test_AnEmptyBatchPaysNobody() external {
    assertEq(_distributor.claimBatch(_id, new address[](0), new uint256[](0), new bytes32[][](0)), 0);
  }
}

/// @notice A hundred holders paid in one transaction
/// @notice An asset that looks at the distributor's books from inside a payment, and can claim from inside one
contract DistributorWatchingAsset is ERC20 {
  Distributor public distributor;
  uint256 public watched;
  mapping(address _holder => bool _seen) public sawClaimed;
  mapping(address _holder => uint256 _claimed) public sawTotal;

  // What it claims from inside the payment to `nestedDuring`, once
  address public nestedDuring;
  uint256 public nestedId;
  address public nestedHolder;
  uint256 public nestedAmount;
  bytes32[] public nestedProof;

  constructor() ERC20('Watching', 'WCH') {}

  function mint(
    address _to,
    uint256 _amount
  ) external {
    _mint(_to, _amount);
  }

  function watch(
    Distributor _distributor,
    uint256 _id
  ) external {
    (distributor, watched) = (_distributor, _id);
  }

  function nest(
    address _during,
    uint256 _id,
    address _holder,
    uint256 _amount,
    bytes32[] calldata _proof
  ) external {
    (nestedDuring, nestedId, nestedHolder, nestedAmount, nestedProof) = (_during, _id, _holder, _amount, _proof);
  }

  function _update(
    address _from,
    address _to,
    uint256 _value
  ) internal override {
    super._update(_from, _to, _value);
    if (_from != address(distributor) || address(distributor) == address(0)) return;
    sawClaimed[_to] = distributor.hasClaimed(watched, _to);
    sawTotal[_to] = distributor.distributionOf(watched).claimed;
    if (_to == nestedDuring) {
      nestedDuring = address(0);
      distributor.claim(nestedId, nestedHolder, nestedAmount, nestedProof);
    }
  }
}

/// @notice What an asset sees and can do from inside a payment: the books are written before it is called
contract Distributor_InsideAPayment is DistributorTest {
  DistributorWatchingAsset internal _watching;
  uint256 internal _id;
  uint256 internal _other;

  function setUp() public override {
    super.setUp();
    _watching = new DistributorWatchingAsset();
    _watching.mint(_funder, 10 * _TOTAL);
    vm.prank(_funder);
    _watching.approve(address(_distributor), type(uint256).max);
    _id = _fund();
    _other = _fund();
    _watching.watch(_distributor, _id);
  }

  function _fund() internal returns (uint256 _made) {
    vm.prank(_maker);
    _made = _distributor.propose(_root, IERC20(address(_watching)), _TOTAL, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_made);
  }

  function _batch() internal returns (uint256 _paid) {
    address[] memory _holders = new address[](2);
    uint256[] memory _amounts = new uint256[](2);
    bytes32[][] memory _proofs = new bytes32[][](2);
    (_holders[0], _amounts[0], _proofs[0]) = (_alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    (_holders[1], _amounts[1], _proofs[1]) = (_bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
    vm.prank(_stranger);
    _paid = _distributor.claimBatch(_id, _holders, _amounts, _proofs);
  }

  function test_DuringAClaimTheBooksAlreadyShowIt() external {
    _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertTrue(_watching.sawClaimed(_alice));
    assertEq(_watching.sawTotal(_alice), _ALICE_SHARE);
  }

  function test_DuringEachPaymentOfABatchTheBooksAlreadyShowIt() external {
    assertEq(_batch(), 2);
    assertTrue(_watching.sawClaimed(_alice), 'alice, during her payment');
    assertEq(_watching.sawTotal(_alice), _ALICE_SHARE, 'the total, during the first payment');
    assertTrue(_watching.sawClaimed(_bob), 'bob, during his payment');
    assertEq(_watching.sawTotal(_bob), _TOTAL, 'the total, during the second payment');
  }

  /// @dev A claim of another distribution from inside a payment goes through, as it would from outside
  function test_AClaimOfAnotherDistributionFromInsideAPaymentIsPaid() external {
    _watching.nest(_alice, _other, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertEq(_batch(), 2);
    assertEq(_watching.balanceOf(_alice), 2 * _ALICE_SHARE);
    assertTrue(_distributor.hasClaimed(_other, _alice));
    assertEq(_distributor.distributionOf(_other).claimed, _ALICE_SHARE);
    assertEq(_distributor.distributionOf(_id).claimed, _TOTAL);
  }

  /// @dev A later row's holder claims from inside an earlier row's payment: it is paid once, the batch passes over
  ///      its row, and the total is what was paid
  function test_ALaterRowsHolderThatClaimsFromInsideAnEarlierPaymentIsPaidOnce() external {
    _watching.nest(_alice, _id, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimSkipped(_id, _bob, IDistributor.ClaimSkip.ALREADY_CLAIMED);
    assertEq(_batch(), 1);
    assertEq(_watching.balanceOf(_alice), _ALICE_SHARE);
    assertEq(_watching.balanceOf(_bob), _BOB_SHARE);
    assertEq(_distributor.distributionOf(_id).claimed, _TOTAL);
    assertEq(_watching.balanceOf(address(_distributor)), _TOTAL, 'the other distribution, untouched');
  }

  /// @dev The holder being paid claims its own row again from inside its payment: the claim is refused, so the
  ///      payment fails, the row is passed over and nothing of it stands
  function test_AHolderThatClaimsItsOwnRowAgainFromInsideItsPaymentIsNotPaidTwice() external {
    _watching.nest(_alice, _id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionClaimSkipped(_id, _alice, IDistributor.ClaimSkip.PAYMENT_FAILED);
    assertEq(_batch(), 1);
    assertEq(_watching.balanceOf(_alice), 0);
    assertFalse(_distributor.hasClaimed(_id, _alice));
    assertEq(_distributor.distributionOf(_id).claimed, _BOB_SHARE);
  }
}

contract Distributor_ClaimBatchOfAHundred is DistributorTest {
  uint256 internal constant _HOLDERS = 100;

  function test_AHundredHoldersArePaidInOneTransaction() external {
    address[] memory _holders = new address[](_HOLDERS);
    uint256[] memory _amounts = new uint256[](_HOLDERS);
    bytes32[] memory _leaves = new bytes32[](_HOLDERS);
    uint256 _sum;
    for (uint256 _i; _i < _HOLDERS; ++_i) {
      _holders[_i] = address(uint160(0x1000 + _i));
      _amounts[_i] = 10 + _i;
      _sum += _amounts[_i];
      _leaves[_i] = _leaf(_holders[_i], _amounts[_i]);
      _canReceive(_holders[_i], true);
    }
    (bytes32 _bigRoot, bytes32[][] memory _proofs) = _tree(_leaves);
    vm.prank(_maker);
    uint256 _id = _distributor.propose(_bigRoot, IERC20(address(_asset)), _sum, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_id);

    vm.prank(_stranger);
    assertEq(_distributor.claimBatch(_id, _holders, _amounts, _proofs), _HOLDERS);
    for (uint256 _i; _i < _HOLDERS; ++_i) {
      assertEq(_asset.balanceOf(_holders[_i]), _amounts[_i]);
    }
    assertEq(_distributor.distributionOf(_id).claimed, _sum);
  }

  /// @dev A Merkle tree over the leaves with sorted pairs, as `MerkleProof` reads it. A node with no sibling moves up
  function _tree(
    bytes32[] memory _leaves
  ) internal pure returns (bytes32 _treeRoot, bytes32[][] memory _proofs) {
    uint256 _count = _leaves.length;
    _proofs = new bytes32[][](_count);
    uint256[] memory _position = new uint256[](_count);
    for (uint256 _i; _i < _count; ++_i) {
      _position[_i] = _i;
    }
    bytes32[] memory _level = _leaves;
    while (_level.length > 1) {
      bytes32[] memory _next = new bytes32[]((_level.length + 1) / 2);
      for (uint256 _i; _i < _count; ++_i) {
        uint256 _sibling = _position[_i] ^ 1;
        if (_sibling < _level.length) _proofs[_i] = _append(_proofs[_i], _level[_sibling]);
        _position[_i] /= 2;
      }
      for (uint256 _j; _j < _next.length; ++_j) {
        _next[_j] =
          2 * _j + 1 < _level.length ? Hashes.commutativeKeccak256(_level[2 * _j], _level[2 * _j + 1]) : _level[2 * _j];
      }
      _level = _next;
    }
    _treeRoot = _level[0];
  }

  function _append(
    bytes32[] memory _path,
    bytes32 _node
  ) internal pure returns (bytes32[] memory _longer) {
    _longer = new bytes32[](_path.length + 1);
    for (uint256 _i; _i < _path.length; ++_i) {
      _longer[_i] = _path[_i];
    }
    _longer[_path.length] = _node;
  }
}

contract Distributor_Sweep is DistributorTest {
  uint256 internal _id;

  function setUp() public override {
    super.setUp();
    _id = _approved();
  }

  function test_BeforeTheExpiryItReverts() external {
    vm.warp(_EXPIRY);
    vm.expectRevert(IDistributor.Distributor_NotExpired.selector);
    _distributor.sweep(_id);
  }

  function test_BeforeApprovalItReverts() external {
    uint256 _pending = _proposed();
    vm.warp(uint256(_EXPIRY) + 1);
    vm.expectRevert(IDistributor.Distributor_NotApproved.selector);
    _distributor.sweep(_pending);
  }

  function testFuzz_AfterTheExpiryWhatIsUnclaimedGoesBack(
    address _caller
  ) external {
    _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    uint256 _before = _asset.balanceOf(_funder);
    vm.warp(uint256(_EXPIRY) + 1);
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionSwept(_id, _BOB_SHARE);
    vm.prank(_caller);
    _distributor.sweep(_id);
    assertEq(_asset.balanceOf(_funder), _before + _BOB_SHARE);
    assertEq(_asset.balanceOf(address(_distributor)), 0);
  }

  /// @dev Anyone can sweep, so a sweep with nothing left must be silent: no event to index and no transfer of nothing
  function test_ASecondSweepPaysNothingAndEmitsNothing() external {
    vm.warp(uint256(_EXPIRY) + 1);
    _distributor.sweep(_id);
    uint256 _before = _asset.balanceOf(_funder);
    vm.expectCall(address(_asset), abi.encodeWithSelector(IERC20.transfer.selector), 0);
    vm.recordLogs();
    _distributor.sweep(_id);
    assertEq(vm.getRecordedLogs().length, 0);
    assertEq(_asset.balanceOf(_funder), _before);
  }
}

/// @notice An asset that claims another row from inside a payment and then answers false without reverting: what that
///         nested claim did stands, so taking this payment back must not take the nested one's count with it
contract DistributorFalseAnsweringAsset is ERC20 {
  Distributor public distributor;
  address public failFor;
  uint256 public nestedId;
  address public nestedHolder;
  uint256 public nestedAmount;
  bytes32[] public nestedProof;

  constructor() ERC20('False', 'FLS') {}

  function mint(
    address _to,
    uint256 _amount
  ) external {
    _mint(_to, _amount);
  }

  function nest(
    Distributor _distributor,
    address _failFor,
    uint256 _id,
    address _holder,
    uint256 _amount,
    bytes32[] calldata _proof
  ) external {
    (distributor, failFor, nestedId, nestedHolder, nestedAmount, nestedProof) =
    (_distributor, _failFor, _id, _holder, _amount, _proof);
  }

  function transfer(
    address _to,
    uint256 _value
  ) public override returns (bool _ok) {
    if (_to == failFor) {
      failFor = address(0);
      distributor.claim(nestedId, nestedHolder, nestedAmount, nestedProof);
      return false;
    }
    _ok = super.transfer(_to, _value);
  }
}

contract Distributor_APaymentAnsweredFalse is DistributorTest {
  function test_ANestedClaimKeepsItsCount() external {
    DistributorFalseAnsweringAsset _false = new DistributorFalseAnsweringAsset();
    _false.mint(_funder, _TOTAL);
    vm.prank(_funder);
    _false.approve(address(_distributor), type(uint256).max);
    vm.prank(_maker);
    uint256 _id = _distributor.propose(_root, IERC20(address(_false)), _TOTAL, _EXPIRY, _funder);
    vm.prank(_checker);
    _distributor.approve(_id);
    _false.nest(_distributor, _alice, _id, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));

    address[] memory _holders = new address[](1);
    uint256[] memory _amounts = new uint256[](1);
    bytes32[][] memory _proofs = new bytes32[][](1);
    (_holders[0], _amounts[0], _proofs[0]) = (_alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
    assertEq(_distributor.claimBatch(_id, _holders, _amounts, _proofs), 0);
    assertEq(_false.balanceOf(_bob), _BOB_SHARE);
    assertEq(_false.balanceOf(_alice), 0);
    assertFalse(_distributor.hasClaimed(_id, _alice));
    assertEq(_distributor.distributionOf(_id).claimed, _BOB_SHARE, 'the nested claim stays counted');
  }
}

/// @notice After the expiry the token's agent can send what is unclaimed to another account, for a funder the asset
///         will not pay: the distributor is immutable, so nothing else could
contract Distributor_RecoverSweep is DistributorTest {
  bytes32 internal constant _AGENT_ROLE = keccak256('AGENT_ROLE');
  address internal _agent = makeAddr('agent');
  address internal _treasury = makeAddr('treasury');
  uint256 internal _id;

  function setUp() public override {
    super.setUp();
    _grant(_AGENT_ROLE, _agent);
    _id = _approved();
    _distributor.claim(_id, _alice, _ALICE_SHARE, _proof(_leaf(_bob, _BOB_SHARE)));
  }

  function test_TheAgentSendsWhatIsLeftWhenTheFunderIsRefused() external {
    vm.warp(_EXPIRY + 1);
    vm.mockCallRevert(address(_asset), abi.encodeCall(IERC20.transfer, (_funder, _BOB_SHARE)), 'blocked');
    vm.expectRevert();
    _distributor.sweep(_id);
    vm.clearMockedCalls();
    _grant(_AGENT_ROLE, _agent);
    vm.expectEmit(address(_distributor));
    emit IDistributor.DistributionSweepRecovered(_id, _treasury, _BOB_SHARE, _agent);
    vm.prank(_agent);
    _distributor.recoverSweep(_id, _treasury);
    assertEq(_asset.balanceOf(_treasury), _BOB_SHARE);
    assertEq(_distributor.distributionOf(_id).claimed, _TOTAL);
    _distributor.sweep(_id);
    assertEq(_asset.balanceOf(address(_distributor)), 0);
  }

  function test_BeforeTheExpiryItReverts() external {
    vm.warp(_EXPIRY);
    vm.expectRevert(IDistributor.Distributor_NotExpired.selector);
    vm.prank(_agent);
    _distributor.recoverSweep(_id, _treasury);
  }

  function test_OnlyTheTokensAgent() external {
    vm.warp(_EXPIRY + 1);
    vm.expectRevert(_unauthorized(_stranger));
    vm.prank(_stranger);
    _distributor.recoverSweep(_id, _treasury);
  }

  function test_AZeroAccountIsRefused() external {
    vm.warp(_EXPIRY + 1);
    vm.expectRevert(IDistributor.Distributor_InvalidValue.selector);
    vm.prank(_agent);
    _distributor.recoverSweep(_id, address(0));
  }

  function test_ADistributionNotApprovedIsRefused() external {
    uint256 _proposedOnly = _proposed();
    vm.warp(_EXPIRY + 1);
    vm.expectRevert(IDistributor.Distributor_NotApproved.selector);
    vm.prank(_agent);
    _distributor.recoverSweep(_proposedOnly, _treasury);
  }

  function test_WithNothingLeftItMovesNothing() external {
    _distributor.claim(_id, _bob, _BOB_SHARE, _proof(_leaf(_alice, _ALICE_SHARE)));
    vm.warp(_EXPIRY + 1);
    vm.prank(_agent);
    _distributor.recoverSweep(_id, _treasury);
    assertEq(_asset.balanceOf(_treasury), 0);
  }
}
