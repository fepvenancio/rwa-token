// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';
import {MerkleProof} from '@openzeppelin/contracts/utils/cryptography/MerkleProof.sol';

import {IDistributor} from 'interfaces/IDistributor.sol';
import {IERC7943Fungible} from 'interfaces/IERC7943Fungible.sol';

/**
 * @title Distributor
 * @notice Pays a funded distribution to a token's holders, as specified in `IDistributor`
 * @dev Immutable, one per token. It has no reentrancy guard and needs none: every function writes its books before it
 *      calls the asset, so an asset that calls back finds a claim already recorded, and a holder can claim another
 *      distribution from inside its payment
 */
contract Distributor is IDistributor {
  using SafeERC20 for IERC20;

  /**
   * @notice Stored distribution with asset, expiry and approval flag packed into one slot
   * @param root The Merkle root of `(holder, amount)`
   * @param asset What it pays
   * @param expiry The last moment a holder can claim
   * @param approved Whether a checker approved and funded it
   * @param total What it pays in all
   * @param claimed What has been claimed or swept
   * @param maker Who proposed it, who may not approve it
   * @param funder Who pays for it, and gets back what is unclaimed
   */
  struct StoredDistribution {
    bytes32 root;
    IERC20 asset;
    uint64 expiry;
    bool approved;
    uint256 total;
    uint256 claimed;
    address maker;
    address funder;
  }

  /**
   * @notice What a batch reads once for all its rows: the fields of a distribution that never change once approved
   * @param id The distribution id
   * @param root The Merkle root
   * @param asset What it pays
   * @param total What it pays in all
   */
  struct Batch {
    uint256 id;
    bytes32 root;
    IERC20 asset;
    uint256 total;
  }

  /// @inheritdoc IDistributor
  bytes32 public constant DISTRIBUTION_MAKER_ROLE = keccak256('DISTRIBUTION_MAKER_ROLE');

  /// @inheritdoc IDistributor
  bytes32 public constant CHECKER_ROLE = keccak256('CHECKER_ROLE');

  /// @notice The token's role that may send a remainder elsewhere, asked of the token at call time
  bytes32 internal constant _AGENT_ROLE = keccak256('AGENT_ROLE');

  /// @inheritdoc IDistributor
  address public immutable TOKEN;

  /// @notice The next distribution's id; the first is 1
  uint256 internal _nextId = 1;

  /// @notice The distributions
  mapping(uint256 _id => StoredDistribution _distribution) internal _distributions;

  /// @inheritdoc IDistributor
  mapping(uint256 _id => mapping(address _holder => bool _claimed)) public hasClaimed;

  /**
   * @notice Deploys it
   * @param _token The token it pays holders of
   */
  constructor(
    address _token
  ) {
    if (_token == address(0)) revert Distributor_InvalidValue();
    TOKEN = _token;
  }

  /// @inheritdoc IDistributor
  function propose(
    bytes32 _root,
    IERC20 _asset,
    uint256 _total,
    uint64 _expiry,
    address _funder
  ) external returns (uint256 _id) {
    _onlyRole(DISTRIBUTION_MAKER_ROLE);
    if (
      _root == bytes32(0) || address(_asset) == address(0) || _total == 0 || _funder == address(0)
        || _expiry <= block.timestamp
    ) revert Distributor_InvalidValue();
    _id = _nextId++;
    StoredDistribution storage _d = _distributions[_id];
    _d.root = _root;
    _d.asset = _asset;
    _d.expiry = _expiry;
    _d.total = _total;
    _d.maker = msg.sender;
    _d.funder = _funder;
    emit DistributionProposed(_id, _root, _asset, _total, _expiry, _funder);
  }

  /// @inheritdoc IDistributor
  function approve(
    uint256 _id
  ) external {
    _onlyRole(CHECKER_ROLE);
    StoredDistribution storage _d = _distributions[_id];
    if (_d.root == bytes32(0)) revert Distributor_NotApproved();
    if (_d.approved) revert Distributor_AlreadyApproved();
    if (block.timestamp > _d.expiry) revert Distributor_Expired();
    if (msg.sender == _d.maker) revert Distributor_SelfApproval();
    _d.approved = true;
    emit DistributionApproved(_id, msg.sender);
    // The funder chose to approve this contract, and a maker and a checker named it.
    // slither-disable-next-line arbitrary-send-erc20
    _d.asset.safeTransferFrom(_d.funder, address(this), _d.total); // aderyn-ignore(arbitrary-transfer-from)
  }

  /// @inheritdoc IDistributor
  function claim(
    uint256 _id,
    address _holder,
    uint256 _amount,
    bytes32[] calldata _proof
  ) external {
    StoredDistribution storage _d = _distributions[_id];
    if (!_d.approved) revert Distributor_NotApproved();
    if (block.timestamp > _d.expiry) revert Distributor_Expired();
    if (hasClaimed[_id][_holder]) revert Distributor_AlreadyClaimed();
    // View interface: compiled to STATICCALL, so the token cannot change any state or re-enter before the writes below.
    // aderyn-ignore-next-line(reentrancy-state-change)
    if (!IERC7943Fungible(TOKEN).canReceive(_holder)) revert Distributor_HolderMayNotReceive(_holder);
    if (!MerkleProof.verifyCalldata(_proof, _d.root, _leafHash(_holder, _amount))) revert Distributor_BadProof();
    uint256 _claimed = _d.claimed;
    if (_amount > _d.total - _claimed) revert Distributor_OverFunding();

    hasClaimed[_id][_holder] = true;
    unchecked {
      _d.claimed = _claimed + _amount;
    }
    emit DistributionClaimed(_id, _holder, _amount);
    _d.asset.safeTransfer(_holder, _amount);
  }

  /// @inheritdoc IDistributor
  function claimBatch(
    uint256 _id,
    address[] calldata _holders,
    uint256[] calldata _amounts,
    bytes32[][] calldata _proofs
  ) external returns (uint256 _paid) {
    uint256 _rows = _holders.length;
    if (_amounts.length != _rows || _proofs.length != _rows) revert Distributor_InvalidValue();
    StoredDistribution storage _d = _distributions[_id];
    if (!_d.approved) revert Distributor_NotApproved();
    if (block.timestamp > _d.expiry) revert Distributor_Expired();
    Batch memory _batch = Batch({id: _id, root: _d.root, asset: _d.asset, total: _d.total});
    // One row cannot stop the others: a holder already paid, one the token refuses and one the asset refuses are
    // passed over. The caller's own errors, a bad proof or a row above the funding, revert the batch.
    for (uint256 _i; _i < _rows;) {
      if (_claimRow(_d, _batch, _holders[_i], _amounts[_i], _proofs[_i])) {
        unchecked {
          ++_paid;
        }
      }
      unchecked {
        ++_i;
      }
    }
  }

  /// @inheritdoc IDistributor
  function sweep(
    uint256 _id
  ) external {
    StoredDistribution storage _d = _distributions[_id];
    if (!_d.approved) revert Distributor_NotApproved();
    if (block.timestamp <= _d.expiry) revert Distributor_NotExpired();
    uint256 _total = _d.total;
    uint256 _left = _total - _d.claimed;
    // Nothing left, as after an earlier sweep or when everything was claimed: nothing to move and nothing to announce.
    // slither-disable-next-line incorrect-equality
    if (_left == 0) return;
    _d.claimed = _total;
    emit DistributionSwept(_id, _left);
    _d.asset.safeTransfer(_d.funder, _left);
  }

  /// @inheritdoc IDistributor
  function recoverSweep(
    uint256 _id,
    address _to
  ) external {
    _onlyRole(_AGENT_ROLE);
    if (_to == address(0)) revert Distributor_InvalidValue();
    StoredDistribution storage _d = _distributions[_id];
    if (!_d.approved) revert Distributor_NotApproved();
    if (block.timestamp <= _d.expiry) revert Distributor_NotExpired();
    uint256 _total = _d.total;
    uint256 _left = _total - _d.claimed;
    // Nothing left: nothing to move and nothing to announce, as in `sweep`.
    // slither-disable-next-line incorrect-equality
    if (_left == 0) return;
    _d.claimed = _total;
    emit DistributionSweepRecovered(_id, _to, _left, msg.sender);
    _d.asset.safeTransfer(_to, _left);
  }

  /// @inheritdoc IDistributor
  function distributionOf(
    uint256 _id
  ) external view returns (Distribution memory _distribution) {
    StoredDistribution storage _d = _distributions[_id];
    _distribution = Distribution({
      root: _d.root,
      asset: _d.asset,
      total: _d.total,
      claimed: _d.claimed,
      expiry: _d.expiry,
      maker: _d.maker,
      funder: _d.funder,
      approved: _d.approved
    });
  }

  /**
   * @notice Pays one row of a batch, or passes it over
   * @param _d The distribution, whose claimed total is read and written for every row: a claim made from inside an
   *        earlier row's payment has moved it
   * @param _batch What the batch read once
   * @param _holder The holder
   * @param _amount Its share
   * @param _proof The Merkle proof
   * @return _paid True if the holder was paid
   */
  function _claimRow(
    StoredDistribution storage _d,
    Batch memory _batch,
    address _holder,
    uint256 _amount,
    bytes32[] calldata _proof
  ) internal returns (bool _paid) {
    if (!MerkleProof.verifyCalldata(_proof, _batch.root, _leafHash(_holder, _amount))) revert Distributor_BadProof();
    uint256 _id = _batch.id;
    if (hasClaimed[_id][_holder]) {
      emit DistributionClaimSkipped(_id, _holder, ClaimSkip.ALREADY_CLAIMED);
      return false;
    }
    if (!IERC7943Fungible(TOKEN).canReceive(_holder)) {
      emit DistributionClaimSkipped(_id, _holder, ClaimSkip.MAY_NOT_RECEIVE);
      return false;
    }
    uint256 _claimed = _d.claimed;
    if (_amount > _batch.total - _claimed) revert Distributor_OverFunding();

    // Recorded before the payment, and taken back if the asset refuses it: a refused payment reverted inside the
    // asset, so nothing it did there stands.
    hasClaimed[_id][_holder] = true;
    unchecked {
      _d.claimed = _claimed + _amount;
    }
    _paid = _batch.asset.trySafeTransfer(_holder, _amount);
    if (_paid) {
      emit DistributionClaimed(_id, _holder, _amount);
    } else {
      hasClaimed[_id][_holder] = false;
      // Taken off, not written back: a claim made from inside the payment, by an asset that then answered false, stands.
      _d.claimed -= _amount;
      emit DistributionClaimSkipped(_id, _holder, ClaimSkip.PAYMENT_FAILED);
    }
  }

  /**
   * @notice Computes the double-hashed Merkle leaf for `(holder, amount)` in scratch space
   * @param _holder The holder
   * @param _amount Its share
   * @return _leaf The leaf hash
   */
  function _leafHash(
    address _holder,
    uint256 _amount
  ) internal pure returns (bytes32 _leaf) {
    assembly ('memory-safe') {
      mstore(0x00, and(_holder, 0xffffffffffffffffffffffffffffffffffffffff))
      mstore(0x20, _amount)
      mstore(0x00, keccak256(0x00, 0x40))
      _leaf := keccak256(0x00, 0x20)
    }
  }

  /**
   * @notice Reverts unless the caller holds a token role, asked live
   * @param _role The role
   */
  function _onlyRole(
    bytes32 _role
  ) private view {
    if (!IAccessControl(TOKEN).hasRole(_role, msg.sender)) revert Distributor_Unauthorized(msg.sender);
  }
}
