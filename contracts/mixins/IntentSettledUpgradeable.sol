// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {SignatureChecker} from '@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {ITransferIntent} from 'interfaces/ITransferIntent.sol';

import {PolicyGatedERC20Upgradeable} from 'contracts/base/PolicyGatedERC20Upgradeable.sol';

/**
 * @title IntentSettledUpgradeable
 * @notice Mixin: the holder signs an EIP-712 `TransferIntent`, EXECUTOR_ROLE executes it
 * @dev Shares the EIP-712 domain with ERC-2612 permit. Signatures are checked with OZ `SignatureChecker`, so EOAs
 *      (ECDSA, low-s only) and ERC-1271 smart accounts are supported. A nonce is chosen by its signer and tracked per signer, one bit each.
 *      Besides the deadline and the nonce, the mixin checks the intent's own fields against each other and the caller:
 *      `executor` (zero means any EXECUTOR_ROLE holder), `validAfter`, and that a stated consideration comes with an
 *      executor. It never enforces the consideration itself: only the executor an intent names can do that
 */
abstract contract IntentSettledUpgradeable is PolicyGatedERC20Upgradeable, ITransferIntent {
  /**
   * @notice ERC-7201 namespaced storage of the mixin
   * @param nonces Each signer's used and cancelled nonces, one bit each: bit `nonce & 0xff` of word `nonce >> 8`. A
   *        signer that numbers its nonces one after the other spends one storage slot for 256 of them; a random nonce
   *        works as well and takes a slot of its own
   * @custom:storage-location erc7201:gated.storage.IntentSettled
   */
  struct IntentSettledStorage {
    mapping(address _signer => mapping(uint256 _word => uint256 _bits)) nonces;
  }

  /// @notice Role allowed to execute signed intents
  bytes32 public constant EXECUTOR_ROLE = keccak256('EXECUTOR_ROLE');

  /// @notice EIP-712 typehash of `TransferIntent`
  bytes32 public constant TRANSFER_INTENT_TYPEHASH = keccak256(
    'TransferIntent(address from,address to,uint256 amount,bytes32 nonce,uint256 deadline,bytes32 ref,address executor,uint256 validAfter,address considerationToken,uint256 considerationAmount)'
  );

  /// @notice keccak256(abi.encode(uint256(keccak256('gated.storage.IntentSettled')) - 1)) & ~bytes32(uint256(0xff))
  bytes32 private constant _INTENT_SETTLED_STORAGE_LOCATION =
    0xcc418472a3060d74aba67f2dfb002694e1ed5ee75dd235bfcf4b429d6fcd3c00;

  /// @inheritdoc ITransferIntent
  function executeTransfer(
    TransferIntent calldata _intent,
    bytes calldata _sig
  ) external onlyRole(EXECUTOR_ROLE) returns (bytes32 _intentHash) {
    address _executor = _msgSender();
    if (block.timestamp > _intent.deadline) revert ERC8473PolicyRejected(Reasons.INTENT_EXPIRED);
    mapping(uint256 _wordKey => uint256 _wordBits) storage _words = _getIntentSettledStorage().nonces[_intent.from];
    (uint256 _word, uint256 _newBits) = _prepareNonce(_words, _intent.nonce);
    _requireIntentTerms(_intent, _executor);

    _intentHash = intentHash(_intent);
    if (!SignatureChecker.isValidSignatureNowCalldata(_intent.from, _intentHash, _sig)) {
      revert ERC8473PolicyRejected(Reasons.BAD_SIGNATURE);
    }

    _words[_word] = _newBits;
    _moveAs(
      _intent.from, _intent.to, _intent.amount, IERC8473Policy.TransferKind.EXECUTED, _intent.ref, _intent.deadline
    );

    // Emitted after the hook's afterTransfer: re-entry is blocked by `_move`'s guard and the hook is attested.
    // slither-disable-next-line reentrancy-events
    emit IntentExecuted(_intentHash, _intent.from, _intent.to, _intent.amount, _executor, _intent.ref);
  }

  /// @inheritdoc ITransferIntent
  function cancelIntent(
    bytes32 _nonce
  ) external {
    address _signer = _msgSender();
    mapping(uint256 _wordKey => uint256 _wordBits) storage _words = _getIntentSettledStorage().nonces[_signer];
    (uint256 _word, uint256 _newBits) = _prepareNonce(_words, _nonce);
    _words[_word] = _newBits;
    emit IntentCancelled(_signer, _nonce);
  }

  /// @inheritdoc ITransferIntent
  function canExecute(
    TransferIntent calldata _intent,
    bytes calldata _sig,
    address _executor
  ) external view returns (bool _ok, bytes32 _reason) {
    _reason = hasRole(EXECUTOR_ROLE, _executor) ? _intentPreflight(_intent, _executor) : Reasons.NOT_EXECUTOR;
    if (
      _reason == Reasons.TRANSFER_OK
        && !SignatureChecker.isValidSignatureNowCalldata(_intent.from, intentHash(_intent), _sig)
    ) {
      _reason = Reasons.BAD_SIGNATURE;
    }
    if (_reason == Reasons.TRANSFER_OK) {
      _reason = _checkTransfer(
        _intent.from,
        _intent.to,
        _intent.amount,
        _executor,
        IERC8473Policy.TransferKind.EXECUTED,
        _intent.ref,
        _intent.deadline,
        true
      );
    }
    _ok = _reason == Reasons.TRANSFER_OK;
  }

  /// @inheritdoc ITransferIntent
  function nonceUsed(
    address _signer,
    bytes32 _nonce
  ) external view returns (bool _used) {
    _used = _nonceUsed(_signer, _nonce);
  }

  /// @inheritdoc ITransferIntent
  function intentHash(
    TransferIntent calldata _intent
  ) public view returns (bytes32 _intentHash) {
    // A struct of static fields encodes in place, so this is the typehash followed by the fields in declaration order,
    // which is what EIP-712 hashes.
    _intentHash = _hashTypedDataV4(keccak256(abi.encode(TRANSFER_INTENT_TYPEHASH, _intent)));
  }

  /// @inheritdoc PolicyGatedERC20Upgradeable
  function supportsInterface(
    bytes4 _interfaceId
  ) public view virtual override returns (bool _supported) {
    _supported = _interfaceId == type(ITransferIntent).interfaceId || super.supportsInterface(_interfaceId);
  }

  /// @notice Initializes the mixin; it has no state to set
  // The mixin has no state; the init keeps the OZ init-chain convention.
  // solhint-disable-next-line style-guide-casing
  function __IntentSettled_init() internal onlyInitializing {} // aderyn-ignore(empty-block)

  /**
   * @notice Reverts unless the intent's executor, consideration, `validAfter` and receiver checks pass
   * @param _intent The intent
   * @param _executor The account calling `executeTransfer`
   */
  function _requireIntentTerms(
    TransferIntent calldata _intent,
    address _executor
  ) private view {
    bytes32 _reason = _intentTermsPreflight(_intent, _executor);
    if (_reason != Reasons.TRANSFER_OK) revert ERC8473PolicyRejected(_reason);
  }

  /**
   * @notice Checks that do not depend on the signature, in this order: the deadline (inclusive), the nonce, that a
   *         stated consideration has an executor, that `_executor` is the named executor, `validAfter` (inclusive), and
   *         that the intent pays someone
   * @param _intent The intent
   * @param _executor The account calling `executeTransfer`, or the one `canExecute` asks about
   * @return _reason The reason code
   */
  function _intentPreflight(
    TransferIntent calldata _intent,
    address _executor
  ) private view returns (bytes32 _reason) {
    if (block.timestamp > _intent.deadline) return Reasons.INTENT_EXPIRED;
    if (_nonceUsed(_intent.from, _intent.nonce)) return Reasons.NONCE_USED;
    _reason = _intentTermsPreflight(_intent, _executor);
  }

  /**
   * @notice Checks the intent fields after deadline and nonce: consideration/executor, `validAfter` and receiver
   * @param _intent The intent
   * @param _executor The account calling `executeTransfer`, or the one `canExecute` asks about
   * @return _reason The reason code
   */
  function _intentTermsPreflight(
    TransferIntent calldata _intent,
    address _executor
  ) private view returns (bytes32 _reason) {
    if (_intent.executor == address(0)) {
      if (_intent.considerationToken != address(0) || _intent.considerationAmount != 0) {
        return Reasons.CONSIDERATION_NEEDS_EXECUTOR;
      }
    } else if (_intent.executor != _executor) {
      return Reasons.WRONG_EXECUTOR;
    }
    if (block.timestamp < _intent.validAfter) return Reasons.INTENT_NOT_YET_VALID;
    if (_intent.to == address(0)) return Reasons.ZERO_RECEIVER;
    _reason = Reasons.TRANSFER_OK;
  }

  /**
   * @notice Checks that a nonce bit is unused and computes the updated bitmap word to write
   * @param _words The signer's nonce bitmap mapping
   * @param _nonce The nonce to consume
   * @return _word The bitmap word key
   * @return _newBits The bitmap word with `_nonce`'s bit set
   */
  function _prepareNonce(
    mapping(uint256 _wordKey => uint256 _wordBits) storage _words,
    bytes32 _nonce
  ) private view returns (uint256 _word, uint256 _newBits) {
    _word = uint256(_nonce) >> 8;
    uint256 _bit = 1 << (uint256(_nonce) & 0xff);
    uint256 _bits = _words[_word];
    if (_bits & _bit != 0) revert ERC8473PolicyRejected(Reasons.NONCE_USED);
    _newBits = _bits | _bit;
  }

  /**
   * @notice Whether a signer's nonce was used or cancelled
   * @param _signer The signer
   * @param _nonce The nonce
   * @return _used True if used
   */
  function _nonceUsed(
    address _signer,
    bytes32 _nonce
  ) private view returns (bool _used) {
    _used = _getIntentSettledStorage().nonces[_signer][uint256(_nonce) >> 8] & (1 << (uint256(_nonce) & 0xff)) != 0;
  }

  /**
   * @notice The ERC-7201 storage of the mixin
   * @return $ The storage pointer
   */
  function _getIntentSettledStorage() private pure returns (IntentSettledStorage storage $) {
    assembly ('memory-safe') {
      $.slot := _INTENT_SETTLED_STORAGE_LOCATION
    }
  }
}
