// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {ISettlementWindowRule} from 'interfaces/ISettlementWindowRule.sol';

import {BaseRule} from 'contracts/hooks/BaseRule.sol';

/**
 * @title SettlementWindowRule
 * @notice Daily UTC settlement window with a weekday mask for EXECUTED movements, as specified in
 *         `ISettlementWindowRule`
 */
contract SettlementWindowRule is BaseRule, ISettlementWindowRule {
  /// @inheritdoc ISettlementWindowRule
  uint8 public constant MON_TO_FRI = 0x1F;

  /// @notice The token role allowed to set windows (OZ DEFAULT_ADMIN_ROLE)
  bytes32 private constant _DEFAULT_ADMIN_ROLE = 0x00;

  /// @notice The window per token; `dayMask == 0` when not configured
  mapping(address _token => Window _window) internal _windows;

  /// @inheritdoc ISettlementWindowRule
  function setWindow(
    address _token,
    uint32 _open,
    uint32 _close,
    uint8 _dayMask
  ) external {
    // View interface: compiled to STATICCALL, so the token cannot change any state (test: *_TokenCallsAreStatic).
    // aderyn-ignore-next-line(reentrancy-state-change)
    if (!IAccessControl(_token).hasRole(_DEFAULT_ADMIN_ROLE, msg.sender)) {
      revert SettlementWindowRule_OnlyTokenAdmin(_token, msg.sender);
    }
    if (_open >= 1 days || _close >= 1 days || _open == _close || _dayMask == 0 || _dayMask >= 0x80) {
      revert SettlementWindowRule_InvalidWindow();
    }
    _windows[_token] = Window({open: _open, close: _close, dayMask: _dayMask});
    emit WindowSet(_token, _open, _close, _dayMask);
  }

  /// @inheritdoc IComplianceRule
  function check(
    IERC8473Policy.TransferContext calldata _ctx
  ) external view returns (bytes32 _reason) {
    if (_ctx.kind != IERC8473Policy.TransferKind.EXECUTED) return Reasons.TRANSFER_OK;
    Window storage _window = _windows[_ctx.token];
    if (!_isOpen(_window.open, _window.close, _window.dayMask, block.timestamp)) return Reasons.WINDOW_CLOSED;
    _reason = Reasons.TRANSFER_OK;
  }

  /// @inheritdoc ISettlementWindowRule
  function isOpen(
    address _token,
    uint256 _timestamp
  ) external view returns (bool _open) {
    Window storage _window = _windows[_token];
    _open = _isOpen(_window.open, _window.close, _window.dayMask, _timestamp);
  }

  /// @inheritdoc ISettlementWindowRule
  function windowOf(
    address _token
  ) external view returns (Window memory _window) {
    _window = _windows[_token];
  }

  /// @inheritdoc IComplianceRule
  function ruleId() external pure returns (bytes32 _ruleId) {
    _ruleId = keccak256('SettlementWindowRule.v1');
  }

  /// @inheritdoc BaseRule
  function supportsInterface(
    bytes4 _interfaceId
  ) public view override returns (bool _supported) {
    _supported = _interfaceId == type(ISettlementWindowRule).interfaceId || super.supportsInterface(_interfaceId);
  }

  /**
   * @notice Whether a window is open at a timestamp
   * @dev Weekday = ((ts / 1 days) + 3) % 7 with Monday = 0; yesterday = ((ts / 1 days) + 2) % 7. An overnight window
   *      (`open > close`) belongs to the day it opened
   * @param _open Opening second of the UTC day, inclusive
   * @param _close Closing second of the UTC day, exclusive
   * @param _dayMask Enabled weekdays, bit 0 = Monday ... bit 6 = Sunday; 0 means not configured
   * @param _timestamp The unix timestamp
   * @return _openNow True if open; false when not configured
   */
  function _isOpen(
    uint32 _open,
    uint32 _close,
    uint8 _dayMask,
    uint256 _timestamp
  ) internal pure returns (bool _openNow) {
    if (_dayMask == 0) return false;
    // Calendar arithmetic on the timestamp, not randomness.
    // slither-disable-start weak-prng
    uint256 _second = _timestamp % 1 days;
    if (_open < _close) {
      if (_second < _open || _second >= _close) return false;
      // Calendar constants: 7 days a week, and 1970-01-01 was a Thursday, so +3 makes Monday 0.
      // aderyn-ignore-next-line(literal-instead-of-constant)
      uint256 _today = ((_timestamp / 1 days) + 3) % 7;
      return _dayMask & (1 << _today) != 0;
    }
    if (_second >= _open) {
      // Calendar constants, as above: 7 days a week, +3 makes Monday 0.
      // aderyn-ignore-next-line(literal-instead-of-constant)
      uint256 _today = ((_timestamp / 1 days) + 3) % 7;
      return _dayMask & (1 << _today) != 0;
    }
    if (_second >= _close) return false;
    // Calendar constants: +3 makes Monday 0 and +6 mod 7 is the previous weekday, so +2 mod 7 is yesterday directly.
    // aderyn-ignore-next-line(literal-instead-of-constant)
    uint256 _yesterday = ((_timestamp / 1 days) + 2) % 7;
    // slither-disable-end weak-prng
    _openNow = _dayMask & (1 << _yesterday) != 0;
  }
}
