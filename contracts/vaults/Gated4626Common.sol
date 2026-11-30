// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ERC20Upgradeable} from '@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol';
import {ERC4626Upgradeable} from '@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

import {IFeeModel} from 'interfaces/IFeeModel.sol';
import {IGated4626Vault} from 'interfaces/IGated4626Vault.sol';
import {IPortfolio} from 'interfaces/IPortfolio.sol';

import {PolicyGatedERC20Upgradeable} from 'contracts/base/PolicyGatedERC20Upgradeable.sol';
import {GatedVaultBase} from 'contracts/vaults/GatedVaultBase.sol';

/**
 * @title Gated4626Common
 * @notice What `Gated4626Vault` and `Gated4626Management` share: the storage they both act on and how the value is
 *         counted
 * @dev Its own contract, so that the two cannot disagree on the layout or on a count
 */
abstract contract Gated4626Common is ERC4626Upgradeable, GatedVaultBase {
  /**
   * @notice ERC-7201 namespaced storage of the vault. All of it is unused while no portfolio is plugged
   * @param portfolio The portfolio; zero while the vault keeps its own money
   * @param lastAt When `last` was counted
   * @param exitOnly Whether an earlier portfolio wrote off an adapter, or a count found the value fallen by more than half
   * @param feeModel The fee model, or zero for none
   * @param markMovedAt When the mark last moved
   * @param lastFeeAt When a fee was last charged
   * @param last The value last counted
   * @param maxRateBps The most the counted value may rise in a year
   * @param feesOwed Fees charged and not yet paid
   * @param mark The high-water mark
   * @custom:storage-location erc7201:gated.storage.Gated4626Vault
   */
  struct Gated4626Storage {
    address portfolio;
    uint64 lastAt;
    bool exitOnly;
    address feeModel;
    uint64 markMovedAt;
    uint64 lastFeeAt;
    uint256 last;
    uint256 maxRateBps;
    uint256 feesOwed;
    uint256 mark;
    uint256 paidSinceMark;
  }

  /// @notice A year's worth of the rate's denominator: basis points per year, in seconds
  uint256 internal constant _RATE_DENOMINATOR = 1e4 * 365 days;

  /// @notice A price's scale: assets per this many share units
  uint256 internal constant _PRICE_SCALE = 1e18;

  /// @notice The virtual shares of the decimals offset: share units per unit of the asset at par. Fewer share units
  ///         than this count as no shares
  uint256 internal constant _VIRTUAL_SHARES = 1e6;

  /// @notice The mark at par, the lowest it can be: getting back to par recovers principal, and is no gain
  uint256 internal constant _PAR_MARK = _PRICE_SCALE / _VIRTUAL_SHARES;

  /// @notice keccak256(abi.encode(uint256(keccak256('gated.storage.Gated4626Vault')) - 1)) & ~bytes32(uint256(0xff))
  // Read in assembly by the ERC-7201 accessor (test: Gated4626VaultPortfolio_Storage).
  // aderyn-ignore-next-line(unused-state-variable)
  bytes32 private constant _GATED_4626_STORAGE_LOCATION =
    0xf7c5c9bdda2a603a74c9f186cabeac6180f7b0be68bbe7656cfbf1baf4988200;

  /// @inheritdoc ERC4626Upgradeable
  function decimals() public view override(ERC20Upgradeable, ERC4626Upgradeable) returns (uint8 _decimals) {
    _decimals = super.decimals();
  }

  /**
   * @notice Routes every share movement through the policy hook
   * @param _from The sender, or address(0) on deposit
   * @param _to The receiver, or address(0) on redemption
   * @param _value The share amount
   */
  function _update(
    address _from,
    address _to,
    uint256 _value
  ) internal override(ERC20Upgradeable, PolicyGatedERC20Upgradeable) {
    super._update(_from, _to, _value);
  }

  /// @notice Brings the counted value up to date and charges any fee; does nothing with no portfolio or no usable price
  function _accrue() internal {
    Gated4626Storage storage $ = _getGated4626Storage();
    address _portfolio = $.portfolio;
    if (_portfolio == address(0)) return;
    (bool _stopped, uint256 _counted, uint256 _supply, bool _stalled) = _countAndCheck($, IPortfolio(_portfolio));
    if (!_stopped) _recordAccrual($, _counted, _supply, _stalled);
  }

  /**
   * @notice Records a count, closes deposits if the value fell by more than half, and charges any fee due
   * @param $ The vault's storage
   * @param _counted The value counted before the fee
   * @param _supply The current share supply
   * @param _stalled Whether the limit held the value where it was although the reading is above it
   */
  function _recordAccrual(
    Gated4626Storage storage $,
    uint256 _counted,
    uint256 _supply,
    bool _stalled
  ) internal {
    uint256 _last = $.last;
    if (!$.exitOnly && _fellTooFar(_counted, _last, _supply)) {
      $.exitOnly = true;
      emit IGated4626Vault.DepositsClosed(_counted, _last);
    }
    // A count the limit held where it was, its step over the time since rounding to nothing, keeps the limit's clock: on
    // a small value a count every block would otherwise hold the value down for good. Any other count restarts it.
    if (!_stalled) $.lastAt = uint64(block.timestamp);
    address _feeModel = $.feeModel;
    if (_feeModel == address(0)) {
      $.last = _counted;
      emit IGated4626Vault.Accrued(_counted, 0);
      return;
    }
    (uint256 _fee, uint256 _newMark, bool _markMoved, uint256 _paidSince) = _quoteFee($, _feeModel, _counted, _supply);
    $.last = _counted - _fee;
    emit IGated4626Vault.Accrued(_counted, _fee);
    $.feesOwed += _fee;
    $.mark = _newMark;
    $.paidSinceMark = _paidSince;
    $.lastFeeAt = uint64(block.timestamp);
    if (_markMoved) $.markMovedAt = uint64(block.timestamp);
  }

  /**
   * @notice Reads the portfolio once to check whether dealing is stopped and compute the value to count before fees
   * @dev Dealing stops when the price is not fresh, or when the value net of fees reads nothing although holders with
   *      at least `_VIRTUAL_SHARES` have a value counted (matching `Gated4626Adapter._targetDeals`). With no shares,
   *      or fewer share units than `_VIRTUAL_SHARES`, nothing is anyone's: `_counted` is zero so the next investor
   *      buys at par. When no price is fresh, `_counted` is the last counted value. The value is read before the
   *      freshness, so a read that ran out of gas inside leaves too little for a fresh answer. A counted value of nothing
   *      with shares left grows again from one unit, under the limit
   * @param $ The vault's storage
   * @param _portfolio The plugged portfolio
   * @return _stopped True when no usable price can be dealt at
   * @return _counted The value counted before any fee due now
   * @return _supply The current share supply (0 when no price is fresh)
   * @return _stalled True when the reading is above the last count and the limit, with a rate above zero, held the value
   *         there: its step over the time since rounds to nothing
   */
  function _countAndCheck(
    Gated4626Storage storage $,
    IPortfolio _portfolio
  ) internal view returns (bool _stopped, uint256 _counted, uint256 _supply, bool _stalled) {
    uint256 _last = $.last;
    _supply = totalSupply();
    uint256 _priced = _supply < _VIRTUAL_SHARES ? 0 : _pricedValue(_portfolio);
    if (!_priceFresh(_portfolio)) return (true, _last, 0, false);
    if (_supply < _VIRTUAL_SHARES) return (false, 0, _supply, false);
    uint256 _owed = $.feesOwed;
    // With shares left nothing is dealt at a value of nothing: a holder would burn its shares for nothing.
    if (_priced <= _owed) return (true, 0, _supply, false);
    uint256 _net;
    unchecked {
      _net = _priced - _owed;
    }
    uint256 _lastAt = $.lastAt;
    uint256 _base = _last == 0 ? 1 : _last;
    uint256 _rate = $.maxRateBps;
    uint256 _limit = block.timestamp > _lastAt
      ? _base + Math.mulDiv(_base, _rate * (block.timestamp - _lastAt), _RATE_DENOMINATOR)
      : _last;
    _counted = Math.min(_net, _limit);
    // The limit is never below the last count, so with a reading above it this is the count staying where it was.
    _stalled = _net > _last && _counted <= _last && _rate != 0;
  }

  /**
   * @notice The counted value net of any fee due now
   * @param $ The vault's storage
   * @param _counted The value counted before fees
   * @param _supply The current share supply
   * @return _total The value net of fees
   */
  function _netTotalAssets(
    Gated4626Storage storage $,
    uint256 _counted,
    uint256 _supply
  ) internal view returns (uint256 _total) {
    address _feeModel = $.feeModel;
    if (_feeModel == address(0) || _supply < _VIRTUAL_SHARES) return _counted;
    (uint256 _fee,,,) = _quoteFee($, _feeModel, _counted, _supply);
    _total = _counted - _fee;
  }

  /**
   * @notice Quotes the fee model on a counted value, priced as the vault prices a share
   * @dev The model is given the value and the supply with the virtual shares' unit and share units, so its price is
   *      the vault's and the mark's. On that value it can answer a fee one unit above what is counted, which is taken
   *      as all of it
   * @param $ The vault's storage
   * @param _feeModel The fee model, known non-zero
   * @param _counted The value counted before fees
   * @param _supply The current share supply
   * @return _fee The fee due now
   * @return _newMark The mark after that fee
   * @return _markMoved Whether the mark moved
   * @return _paidSince The performance fee charged since the mark last moved, after that fee
   */
  function _quoteFee(
    Gated4626Storage storage $,
    address _feeModel,
    uint256 _counted,
    uint256 _supply
  ) internal view returns (uint256 _fee, uint256 _newMark, bool _markMoved, uint256 _paidSince) {
    if (_supply < _VIRTUAL_SHARES) return (0, _PAR_MARK, true, 0);
    (_fee, _newMark, _markMoved, _paidSince) = IFeeModel(_feeModel)
      .quote(
        _counted + 1,
        _supply + _VIRTUAL_SHARES,
        $.mark,
        block.timestamp - $.markMovedAt,
        block.timestamp - $.lastFeeAt,
        $.paidSinceMark
      );
    if (_fee > _counted) _fee = _counted;
  }

  /**
   * @notice Whether a portfolio can give a price now. One place for a read that several functions make
   * @param _portfolio The portfolio
   * @return _fresh The portfolio's `priceFresh()`
   */
  function _priceFresh(
    IPortfolio _portfolio
  ) internal view returns (bool _fresh) {
    _fresh = _portfolio.priceFresh();
  }

  /**
   * @notice The value a portfolio reports. One place for a read that several functions make
   * @param _portfolio The portfolio
   * @return _value The portfolio's `pricedValue()`
   */
  function _pricedValue(
    IPortfolio _portfolio
  ) internal view returns (uint256 _value) {
    _value = _portfolio.pricedValue();
  }

  /**
   * @notice Whether a portfolio has written off an adapter. One place for a read that two functions make
   * @param _portfolio The portfolio
   * @return _written The portfolio's `writtenOff()`
   */
  function _writtenOff(
    IPortfolio _portfolio
  ) internal view returns (bool _written) {
    _written = _portfolio.writtenOff();
  }

  /**
   * @notice Whether a value counted now is less than half of the last, with holders who bore it, or the last is nothing
   *         while shares remain. Someone depositing at that price would take part of any recovery from them, as after a
   *         write-off. A value counted now of zero is no such fall: it means no shares, which nobody bore, or a read of
   *         nothing, which a count does not write
   * @param _counted The value counted now
   * @param _last The value last counted
   * @param _supply The share supply
   * @return _fell True when it is
   */
  function _fellTooFar(
    uint256 _counted,
    uint256 _last,
    uint256 _supply
  ) internal pure returns (bool _fell) {
    _fell = (_counted != 0 && _counted * 2 < _last) || (_last == 0 && _supply >= _VIRTUAL_SHARES);
  }

  /**
   * @notice Virtual shares offset (V5)
   * @return _offset 6
   */
  function _decimalsOffset() internal pure override returns (uint8 _offset) {
    _offset = 6;
  }

  /**
   * @notice The ERC-7201 storage of the vault
   * @return $ The storage pointer
   */
  function _getGated4626Storage() internal pure returns (Gated4626Storage storage $) {
    assembly ('memory-safe') {
      $.slot := _GATED_4626_STORAGE_LOCATION
    }
  }
}
