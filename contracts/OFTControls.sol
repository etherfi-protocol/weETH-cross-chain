// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {OAppCoreUpgradeable} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/OAppCoreUpgradeable.sol";
import {AllowlistBaseUpgradeable} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {CreditRedirectBaseUpgradeable} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/credit-redirect/CreditRedirectBaseUpgradeable.sol";
import {LanePause} from "./LanePause.sol";

/**
 * @title OFT controls
 * @dev Wires the LayerZero 4.0.27 allowlist and credit redirect modules and the shared LanePause module into
 * the weETH OFT and adapter, behind the repo's existing roles. LayerZero's PauseByID module cannot be inherited
 * next to OpenZeppelin Pausable (both declare `Paused` and `whenNotPaused`), so lane pause is LanePause and the
 * global pause stays on OpenZeppelin Pausable. Message operator calls into the endpoint (clear, nilify, burn)
 * are custom, as LayerZero's messaging channel module needs a newer OApp base than these proxies run.
 * Every control is off after the upgrade: no lane is paused, the allowlist mode is Open and credit redirect
 * is disabled. Only the address zero recipient check is always on. All new state lives in namespaced (ERC-7201) storage.
 */
abstract contract OFTControls is OAppCoreUpgradeable, AllowlistBaseUpgradeable, CreditRedirectBaseUpgradeable, LanePause {
    /// @dev Roles the controls need. Each concrete contract maps these to its own role system.
    enum ControlRole {
        PAUSER,
        UNPAUSER,
        BLACKLISTER,
        WHITELISTER,
        MESSAGE_OPERATOR
    }

    /// @notice LayerZero's BlockedMessageLib on this chain, the library `blockPathway` switches a lane to. It is
    /// fixed in the implementation so a caller cannot pick a registered library that still verifies messages.
    address public immutable BLOCKED_LIB;

    /// @notice An inbound transfer named address zero as its recipient, so nothing was minted or released.
    event UndeliverableCredit(uint32 indexed srcEid, uint256 amountLD);

    error CreditRedirectNotSet();
    error ZeroRecipient();
    error ZeroBlockedLib();
    error NotPauser(address account);

    /// @dev Address 0 is the endpoint's DEFAULT_LIB: switching to it would restore the default library, not block.
    constructor(address _blockedLib) {
        if (_blockedLib == address(0)) revert ZeroBlockedLib();
        BLOCKED_LIB = _blockedLib;
    }

    /// @dev Reverts unless the caller holds `role` in the concrete contract's role system.
    function _checkControlRole(ControlRole role) internal view virtual;

    /// @notice Pauses a lane with the PAUSER role, unpauses it with the UNPAUSER role. Does nothing when the lane
    /// is already in that state, so one repeated lane cannot revert a prepared batch.
    function setLanePaused(uint32 eid, bool paused) external {
        _checkControlRole(paused ? ControlRole.PAUSER : ControlRole.UNPAUSER);
        if (isLanePaused(eid) != paused) _setLanePaused(eid, paused);
    }

    /// @notice Switches the lane's send and receive library to BLOCKED_LIB, so nothing new is sent or verified
    /// on it. The UNPAUSER holds this because the LayerZero delegate is the owner timelock. There is no grace
    /// period, so the old receive library stops verifying at once. A packet verified before the switch can
    /// still execute; pause the lane to hold it. Only the delegate can set the libraries back. A side that already
    /// uses BLOCKED_LIB is left alone, because the endpoint reverts when a library is set to its current value.
    function blockPathway(uint32 eid) external {
        _checkControlRole(ControlRole.UNPAUSER);
        if (
            endpoint.isDefaultSendLibrary(address(this), eid)
                || endpoint.getSendLibrary(address(this), eid) != BLOCKED_LIB
        ) endpoint.setSendLibrary(address(this), eid, BLOCKED_LIB);
        (address receiveLib, bool isDefault) = endpoint.getReceiveLibrary(address(this), eid);
        if (isDefault || receiveLib != BLOCKED_LIB) endpoint.setReceiveLibrary(address(this), eid, BLOCKED_LIB, 0);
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

    /// @notice Sets the escrow that receives a blocked recipient's credit. The allowlist must be this contract, so
    /// the redirect and every other check read the same list, and the escrow cannot be this contract. Both zero
    /// turns the redirect off, which is refused while the allowlist is enforced.
    function setCreditRedirectConfig(CreditRedirectConfig calldata _config) public virtual onlyOwner {
        if (_config.escrow == address(0) && allowlistMode() != AllowlistMode.Open) revert CreditRedirectNotSet();
        if (_config.allowlist != address(0) && _config.allowlist != address(this)) revert InvalidCreditRedirectConfig();
        if (_config.escrow == address(this)) revert InvalidCreditRedirectConfig();
        _setCreditRedirectConfig(_config);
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

    /// @dev Address zero is what the destination reads when the low 20 bytes of `_to` are empty.
    function _requireRecipient(bytes32 _to) internal pure {
        if (uint160(uint256(_to)) == 0) revert ZeroRecipient();
    }

    /// @dev Minting or transferring to address zero reverts, which would leave the message stuck in the endpoint
    /// for good. The credit is skipped instead: the message completes, no rate limit is used, and the tokens
    /// stay burned or locked on the source chain.
    function _isUndeliverable(address _to, uint256 _amountLD, uint32 _srcEid) internal returns (bool) {
        if (_to != address(0)) return false;
        emit UndeliverableCredit(_srcEid, _amountLD);
        return true;
    }

    function _requireAllowlisted(address _user) internal view {
        if (!isAllowlisted(_user)) revert NotAllowlisted(_user, allowlistMode());
    }
}
