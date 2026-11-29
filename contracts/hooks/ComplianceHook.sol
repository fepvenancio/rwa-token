// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {ERC165} from '@openzeppelin/contracts/utils/introspection/ERC165.sol';
import {IERC165} from '@openzeppelin/contracts/utils/introspection/IERC165.sol';

import {Reasons} from 'interfaces/Errors.sol';

import {IComplianceHook} from 'interfaces/IComplianceHook.sol';
import {IComplianceRule} from 'interfaces/IComplianceRule.sol';
import {IERC8473} from 'interfaces/IERC8473.sol';
import {IERC8473Policy} from 'interfaces/IERC8473Policy.sol';
import {IPolicyRegistry} from 'interfaces/IPolicyRegistry.sol';

/**
 * @title ComplianceHook
 * @notice Dispatcher shared by every token of a deployment: each token has its own ordered list of attested rules, first
 *         rejection wins. Not a proxy
 * @dev Fails closed: a token with no rules installed has every movement rejected with `Reasons.NO_RULES`. `REGISTRY` is
 *      the only immutable, so one attestation of the codehash serves every token. A token's rules are set by whoever holds
 *      that token's DEFAULT_ADMIN_ROLE (asked live, as the rules do for their own configuration) or by the token itself.
 *      A token's first list arrives as the data of its first installation, through `onInstall`. All state is keyed by token, so a
 *      token can set its own rules and nobody else's. A rule list's count, its after mask and its first rule share one
 *      storage word
 */
contract ComplianceHook is ERC165, IComplianceHook {
  /**
   * @notice One token's rule set
   * @param afterMask Bit `i` is set iff rule `i` wanted `after_` when the rule set was installed (at most 16 bits)
   * @param count The number of installed rules (at most `MAX_RULES`)
   * @param firstRule The rule at index 0, packed into slot 0 alongside `afterMask` and `count`
   * @param extraRules The rules at indices `1..15`, stored contiguously after slot 0
   */
  struct RuleSet {
    uint16 afterMask;
    uint8 count;
    IComplianceRule firstRule;
    IComplianceRule[15] extraRules;
  }

  /// @inheritdoc IComplianceHook
  uint256 public constant MAX_RULES = 16;

  /// @notice The role that administers a token, in OpenZeppelin's `AccessControl`
  bytes32 private constant _DEFAULT_ADMIN_ROLE = 0x00;

  /// @inheritdoc IComplianceHook
  IPolicyRegistry public immutable REGISTRY;

  /// @notice The rule set of each token
  mapping(address _token => RuleSet _ruleSet) internal _ruleSets;

  /**
   * @notice Deploys the hook
   * @param _registry The registry used to vet rules, and the one every token using this hook must name as its own
   */
  constructor(
    IPolicyRegistry _registry
  ) {
    if (address(_registry) == address(0)) revert ComplianceHook_ZeroAddress();
    REGISTRY = _registry;
  }

  /// @inheritdoc IERC8473Policy
  function afterTransfer(
    IERC8473Policy.TransferContext calldata _ctx
  ) external {
    if (msg.sender != _ctx.token) revert ComplianceHook_OnlyToken(msg.sender);
    RuleSet storage _set = _ruleSets[msg.sender];
    uint256 _mask = _set.afterMask;
    for (uint256 _i; _mask != 0;) {
      if (_mask & 1 != 0) _ruleAt(_set, _i).after_(_ctx);
      unchecked {
        _mask >>= 1;
        ++_i;
      }
    }
  }

  /**
   * @inheritdoc IERC8473Policy
   * @dev Non-empty `_data` is `abi.encode` of the token's ordered rule list, installed as `setRules` installs one, so a
   *      token is live with its policy in the call that installs the hook. Empty `_data` keeps the list the hook
   *      already holds for the token. Every rule in the list is attested and then told, before a new list is stored, and one that refuses
   *      to go live reverts the installation. The list is configuration, not state derived from movements; a rule that keeps such state
   *      answers for it in its own `onInstall`
   */
  function onInstall(
    address _token,
    address _previousPolicy,
    bytes calldata _data
  ) external {
    if (msg.sender != _token) revert ComplianceHook_OnlyToken(msg.sender);
    if (_data.length != 0) {
      IComplianceRule[] memory _list = abi.decode(_data, (IComplianceRule[]));
      bytes32[] memory _ruleIds = _validate(_list);
      uint256 _length = _list.length;
      // Every rule is told before a new list is stored. A rule may ask the previous policy which rules it held for the
      // token, and when the token installs the hook it already has, that previous policy is this hook: it must still
      // answer with the list it held. At most MAX_RULES (16) iterations; a rule that refuses must revert the
      // installation (fail closed).
      // aderyn-ignore-next-line(costly-loop, require-revert-in-loop)
      for (uint256 _i; _i < _length;) {
        _list[_i].onInstall(_token, _previousPolicy);
        unchecked {
          ++_i;
        }
      }
      // The list is stored after the rules are called, on purpose (see above). A rule is attested and cannot come back
      // in: this function accepts only the token, which holds its reentrancy guard for the whole installation, and
      // `setRules` only the token or its admin.
      // slither-disable-next-line reentrancy-no-eth,reentrancy-benign,reentrancy-events
      _store(_token, _list, _ruleIds);
      return;
    }

    RuleSet storage _set = _ruleSets[_token];
    uint256 _keptLength = _set.count;
    // Every rule of the kept list is attested before it is called: an installation is where attestation is checked, so
    // a rule revoked since it was listed does not go live again. At most MAX_RULES (16) iterations.
    // aderyn-ignore-next-line(costly-loop, require-revert-in-loop)
    for (uint256 _i; _i < _keptLength;) {
      IComplianceRule _rule = _ruleAt(_set, _i);
      if (!REGISTRY.isAttested(address(_rule), IPolicyRegistry.AttestKind.RULE)) {
        revert ComplianceHook_NotAttested(address(_rule));
      }
      _rule.onInstall(_token, _previousPolicy);
      unchecked {
        ++_i;
      }
    }
  }

  /// @inheritdoc IComplianceHook
  function setRules(
    address _token,
    IComplianceRule[] calldata _newRules
  ) external {
    // A token sets its own rules (its initialiser has no role the hook could ask about yet); anyone else needs the
    // token's DEFAULT_ADMIN_ROLE, asked live. `hasRole` is a view call, so it cannot change state before the write.
    if (
      msg.sender != _token
        && (_token.code.length == 0 || !IAccessControl(_token).hasRole(_DEFAULT_ADMIN_ROLE, msg.sender))
    ) {
      revert ComplianceHook_NotTokenAdmin(_token, msg.sender);
    }
    // The whole list is validated before any rule is called, and every added rule is told before the list is stored:
    // a rule may ask the policy the token consults which rules it held, and that policy can be this hook.
    bytes32[] memory _ruleIds = _validate(_newRules);
    _tellAdded(_token, _newRules);
    // A rule is attested and cannot come back in: this function accepts only the token or its admin.
    // slither-disable-next-line reentrancy-no-eth,reentrancy-events
    _store(_token, _newRules, _ruleIds);
  }

  /// @inheritdoc IERC8473Policy
  function checkTransfer(
    IERC8473Policy.TransferContext calldata _ctx
  ) external view returns (bytes32 _reason) {
    RuleSet storage _set = _ruleSets[_ctx.token];
    uint256 _length = _set.count;
    if (_length == 0) return Reasons.NO_RULES;
    bytes32 _ruleReason = _set.firstRule.check(_ctx);
    if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
    uint256 _extra = _length - 1;
    for (uint256 _i; _i < _extra;) {
      _ruleReason = _set.extraRules[_i].check(_ctx);
      if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
      unchecked {
        ++_i;
      }
    }
    _reason = Reasons.TRANSFER_OK;
  }

  /// @inheritdoc IERC8473Policy
  function checkReceive(
    address _token,
    address _account
  ) external view returns (bytes32 _reason) {
    RuleSet storage _set = _ruleSets[_token];
    uint256 _length = _set.count;
    if (_length == 0) return Reasons.NO_RULES;
    bytes32 _ruleReason = _set.firstRule.checkReceive(_token, _account);
    if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
    uint256 _extra = _length - 1;
    for (uint256 _i; _i < _extra;) {
      _ruleReason = _set.extraRules[_i].checkReceive(_token, _account);
      if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
      unchecked {
        ++_i;
      }
    }
    _reason = Reasons.TRANSFER_OK;
  }

  /// @inheritdoc IERC8473Policy
  function checkSend(
    address _token,
    address _account
  ) external view returns (bytes32 _reason) {
    RuleSet storage _set = _ruleSets[_token];
    uint256 _length = _set.count;
    if (_length == 0) return Reasons.NO_RULES;
    bytes32 _ruleReason = _set.firstRule.checkSend(_token, _account);
    if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
    uint256 _extra = _length - 1;
    for (uint256 _i; _i < _extra;) {
      _ruleReason = _set.extraRules[_i].checkSend(_token, _account);
      if (_ruleReason != Reasons.TRANSFER_OK) return _ruleReason;
      unchecked {
        ++_i;
      }
    }
    _reason = Reasons.TRANSFER_OK;
  }

  /// @inheritdoc IComplianceHook
  function ruleCount(
    address _token
  ) external view returns (uint256 _count) {
    _count = _ruleSets[_token].count;
  }

  /// @inheritdoc IComplianceHook
  function rules(
    address _token
  ) external view returns (IComplianceRule[] memory _ruleList) {
    _ruleList = _rulesOf(_token);
  }

  /**
   * @inheritdoc IERC8473Policy
   * @dev Always true. The answer may not depend on the caller (ERC-8473, policy requirement 2) and the function takes
   *      no token, so a hook shared by many tokens cannot answer for one of them: it says yes, and `afterTransfer`
   *      returns at once for a token none of whose rules wants it
   */
  function wantsAfterTransfer() external pure returns (bool _wantsAfter) {
    _wantsAfter = true;
  }

  /// @inheritdoc ERC165
  function supportsInterface(
    bytes4 _interfaceId
  ) public view override(ERC165, IERC165) returns (bool _supported) {
    _supported = _interfaceId == type(IERC8473Policy).interfaceId || _interfaceId == type(IComplianceHook).interfaceId
      || super.supportsInterface(_interfaceId);
  }

  /**
   * @notice Tells every rule of a new list that the token's current list does not hold that it is going live
   * @dev The previous policy a rule is given is the one the token consults now, asked live: this hook when it is the
   *      token's policy, and another one while this hook is being prepared for a token that has not installed it yet.
   *      A rule that refuses reverts, and the list stays as it was
   * @param _token The token
   * @param _newRules The validated new rules
   */
  function _tellAdded(
    address _token,
    IComplianceRule[] calldata _newRules
  ) internal {
    RuleSet storage _set = _ruleSets[_token];
    uint256 _oldCount = _set.count;
    uint256 _length = _newRules.length;
    bool _policyLoaded = false;
    address _current = address(0);
    // At most MAX_RULES (16) iterations of each loop; a rule that refuses must revert the change (fail closed).
    // aderyn-ignore-next-line(costly-loop, require-revert-in-loop)
    for (uint256 _i; _i < _length;) {
      IComplianceRule _rule = _newRules[_i];
      bool _held = false;
      for (uint256 _old; _old < _oldCount && !_held;) {
        _held = _ruleAt(_set, _old) == _rule;
        unchecked {
          ++_old;
        }
      }
      if (!_held) {
        if (!_policyLoaded) {
          _current = IERC8473(_token).policy();
          _policyLoaded = true;
        }
        _rule.onInstall(_token, _current);
      }
      unchecked {
        ++_i;
      }
    }
  }

  /**
   * @notice Stores a validated rule set for a token, replacing its current one
   * @param _token The token
   * @param _newRules The new rules, in evaluation order
   * @param _ruleIds Their rule ids, in the same order
   */
  function _store(
    address _token,
    IComplianceRule[] memory _newRules,
    bytes32[] memory _ruleIds
  ) internal {
    RuleSet storage _set = _ruleSets[_token];
    uint256 _oldCount = _set.count;
    uint256 _length = _newRules.length;
    // Clear only trailing slots no longer occupied by the new list. At most MAX_RULES (16) iterations.
    // aderyn-ignore-next-line(costly-loop)
    for (uint256 _old = _length; _old < _oldCount;) {
      _setRuleAt(_set, _old, IComplianceRule(address(0)));
      unchecked {
        ++_old;
      }
    }

    uint256 _mask = 0;
    // At most MAX_RULES (16) iterations.
    // aderyn-ignore-next-line(costly-loop)
    for (uint256 _i; _i < _length;) {
      IComplianceRule _rule = _newRules[_i];
      _setRuleAt(_set, _i, _rule);
      if (_rule.wantsAfter()) _mask |= 1 << _i;
      unchecked {
        ++_i;
      }
    }
    // `_length` is at most 16 and the mask has at most 16 bits, so both narrowings are exact.
    // aderyn-ignore-next-line(unsafe-casting)
    _set.count = uint8(_length);
    // aderyn-ignore-next-line(unsafe-casting)
    _set.afterMask = uint16(_mask);
    emit RuleSetChanged(_token, _ruleIds);
  }

  /**
   * @notice Writes the rule at `_index` in a rule set
   * @param _set The rule set
   * @param _index The position, below `MAX_RULES`
   * @param _rule The rule to store
   */
  function _setRuleAt(
    RuleSet storage _set,
    uint256 _index,
    IComplianceRule _rule
  ) internal {
    if (_index == 0) {
      _set.firstRule = _rule;
    } else {
      unchecked {
        _set.extraRules[_index - 1] = _rule;
      }
    }
  }

  /**
   * @notice Checks a rule list: at most `MAX_RULES`, every rule attested, no two rules of one type
   * @param _newRules The rules
   * @return _ruleIds Their rule ids, in the same order
   */
  function _validate(
    IComplianceRule[] memory _newRules
  ) internal view returns (bytes32[] memory _ruleIds) {
    uint256 _length = _newRules.length;
    if (_length > MAX_RULES) revert ComplianceHook_TooManyRules(_length);
    _ruleIds = new bytes32[](_length);
    // At most MAX_RULES (16) iterations; an invalid rule must revert the whole set (fail closed).
    // aderyn-ignore-next-line(costly-loop, require-revert-in-loop)
    for (uint256 _i; _i < _length;) {
      IComplianceRule _rule = _newRules[_i];
      if (!REGISTRY.isAttested(address(_rule), IPolicyRegistry.AttestKind.RULE)) {
        revert ComplianceHook_NotAttested(address(_rule));
      }
      // `ruleId` is the rule type: one instance of each type per token. The same contract twice shares an id too.
      bytes32 _ruleId = _rule.ruleId();
      // Duplicate check over at most 16 rules; a duplicate must revert the whole set.
      // aderyn-ignore-next-line(require-revert-in-loop)
      for (uint256 _j; _j < _i;) {
        if (_ruleIds[_j] == _ruleId) revert ComplianceHook_DuplicateRule(address(_rule));
        unchecked {
          ++_j;
        }
      }
      _ruleIds[_i] = _ruleId;
      unchecked {
        ++_i;
      }
    }
  }

  /**
   * @notice The ordered rule list of a token
   * @param _token The token
   * @return _ruleList The rules, in evaluation order
   */
  function _rulesOf(
    address _token
  ) internal view returns (IComplianceRule[] memory _ruleList) {
    RuleSet storage _set = _ruleSets[_token];
    uint256 _length = _set.count;
    _ruleList = new IComplianceRule[](_length);
    if (_length == 0) return _ruleList;
    _ruleList[0] = _set.firstRule;
    for (uint256 _i = 1; _i < _length;) {
      unchecked {
        _ruleList[_i] = _set.extraRules[_i - 1];
        ++_i;
      }
    }
  }

  /**
   * @notice Reads the rule at `_index` in a rule set
   * @param _set The rule set
   * @param _index The position, below `MAX_RULES`
   * @return _rule The rule at `_index`
   */
  function _ruleAt(
    RuleSet storage _set,
    uint256 _index
  ) internal view returns (IComplianceRule _rule) {
    if (_index == 0) return _set.firstRule;
    unchecked {
      _rule = _set.extraRules[_index - 1];
    }
  }
}
