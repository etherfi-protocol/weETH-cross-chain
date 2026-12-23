// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {OAppCoreUpgradeable} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/OAppCoreUpgradeable.sol";
import {AllowlistBaseUpgradeable} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {CreditRedirectBaseUpgradeable} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/credit-redirect/CreditRedirectBaseUpgradeable.sol";

/**
 * @title OFT controls
 * @dev Wires the LayerZero 4.0.27 allowlist and credit redirect modules into the weETH OFT and adapter, and
 * adds the two small pieces those modules do not cover:
 * - Lane pause per peer endpoint id. LayerZero's PauseByID module cannot be inherited next to OpenZeppelin
 *   Pausable (both declare `Paused` and `whenNotPaused`), and the global pause stays on OpenZeppelin Pausable.
 * - Message operator calls into the endpoint (skip, clear, nilify, burn), as LayerZero's messaging channel
 *   module needs a newer OApp base than these proxies run.
 * Every control is off after the upgrade: no lane is paused, the allowlist mode is Open and credit redirect
 * is disabled. All new state lives in namespaced (ERC-7201) storage.
 */
abstract contract OFTControls is OAppCoreUpgradeable, AllowlistBaseUpgradeable, CreditRedirectBaseUpgradeable {
    /// @dev Roles the controls need. Each concrete contract maps these to its own role system.
    enum ControlRole {
        PAUSER,
        UNPAUSER,
        BLACKLISTER,
        WHITELISTER,
        MESSAGE_OPERATOR
    }

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.LanePause
    struct LanePauseStorage {
        mapping(uint32 eid => bool paused) paused;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.OFTControls.LanePause")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LANE_PAUSE_STORAGE_LOCATION =
        0xf5e07c24aa97361d9e28da9bb4acbbff4c757b8632cfb9a116efef5271709000;

    event LanePauseSet(uint32 indexed eid, bool paused);

    error LanePaused(uint32 eid);
    error CreditRedirectNotSet();

    /// @dev Reverts unless the caller holds `role` in the concrete contract's role system.
    function _checkControlRole(ControlRole role) internal view virtual;

    function isLanePaused(uint32 eid) public view returns (bool) {
        return _getLanePauseStorage().paused[eid];
    }

    /// @notice Pauses a lane with the PAUSER role, unpauses it with the UNPAUSER role.
    function setLanePaused(uint32 eid, bool paused) external {
        _checkControlRole(paused ? ControlRole.PAUSER : ControlRole.UNPAUSER);
        _getLanePauseStorage().paused[eid] = paused;
        // forge-lint: disable-next-line(reentrancy-events) the only call before it is the role read
        emit LanePauseSet(eid, paused);
    }

    /// @notice Blacklist or Whitelist mode needs credit redirect set first, so a blocked recipient's credit
    /// goes to the escrow instead of to the recipient.
    function setAllowlistMode(AllowlistMode _mode) external onlyOwner {
        if (_mode != AllowlistMode.Open && creditRedirectConfig().escrow == address(0)) revert CreditRedirectNotSet();
        _setAllowlistMode(_mode);
    }

    function setBlacklisted(SetAllowlistParam[] calldata _params) external {
        _checkControlRole(ControlRole.BLACKLISTER);
        _setBlacklisted(_params);
    }

    function setWhitelisted(SetAllowlistParam[] calldata _params) external {
        _checkControlRole(ControlRole.WHITELISTER);
        _setWhitelisted(_params);
    }

    /// @notice Sets the escrow and the allowlist it reads (this contract). Cannot be cleared while the allowlist
    /// is enforced.
    function setCreditRedirectConfig(CreditRedirectConfig calldata _config) external onlyOwner {
        if (_config.escrow == address(0) && allowlistMode() != AllowlistMode.Open) revert CreditRedirectNotSet();
        _setCreditRedirectConfig(_config);
    }

    function skip(uint32 _srcEid, bytes32 _sender, uint64 _nonce) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        endpoint.skip(address(this), _srcEid, _sender, _nonce);
    }

    function clear(Origin calldata _origin, bytes32 _guid, bytes calldata _message) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        endpoint.clear(address(this), _origin, _guid, _message);
    }

    function nilify(uint32 _srcEid, bytes32 _sender, uint64 _nonce, bytes32 _payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        endpoint.nilify(address(this), _srcEid, _sender, _nonce, _payloadHash);
    }

    function burn(uint32 _srcEid, bytes32 _sender, uint64 _nonce, bytes32 _payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        endpoint.burn(address(this), _srcEid, _sender, _nonce, _payloadHash);
    }

    function _requireLaneNotPaused(uint32 eid) internal view {
        if (isLanePaused(eid)) revert LanePaused(eid);
    }

    function _requireAllowlisted(address _user) internal view {
        if (!isAllowlisted(_user)) revert NotAllowlisted(_user, allowlistMode());
    }

    function _getLanePauseStorage() private pure returns (LanePauseStorage storage $) {
        assembly {
            $.slot := LANE_PAUSE_STORAGE_LOCATION
        }
    }
}
