// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTAdapterUpgradeable} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/OFTAdapterUpgradeable.sol";
import {SendParam as OFTSendParam} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {PairwiseRateLimiter} from "./PairwiseRateLimiter.sol";
import {OFTControls} from "./OFTControls.sol";

contract EtherfiOFTAdapterUpgradeable is OFTAdapterUpgradeable, AccessControlUpgradeable, PausableUpgradeable, PairwiseRateLimiter, OFTControls {
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant BLACKLISTER_ROLE = keccak256("BLACKLISTER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");
    bytes32 public constant MESSAGE_OPERATOR_ROLE = keccak256("MESSAGE_OPERATOR_ROLE");

    /**
     * @notice PairwiseRateLimiter key that holds the inbound cap shared by every lane (F10). No LayerZero endpoint
     * id is 0, so no lane's own limit uses this key. `_credit` checks it after the lane's own inbound limit, and
     * nothing checks the outbound entry under this key. The owner changes it with `setInboundRateLimits`.
     */
    uint32 public constant AGGREGATE_INBOUND_EID = 0;

    error NotProxyAdmin();
    error EmptyAggregateInboundLimit();

    /**
     * @dev Constructor for EtherfiOFTAdapterUpgradeable
     * @param _token The address of the already deployed weETH token 
     * @param _lzEndpoint The LZ endpoint address
     * @param _blockedLib LayerZero's BlockedMessageLib on this chain, used by `blockPathway`
     */
    constructor(address _token, address _lzEndpoint, address _blockedLib)
        OFTAdapterUpgradeable(_token, _lzEndpoint)
        OFTControls(_blockedLib)
    {
        _disableInitializers();
    }

    /**
     * @dev Initializes the contract
     * @param _owner The contract owner
     * @param _delegate The LZ delegate
     */
    function initialize(address _owner, address _delegate) external virtual reinitializer(2) {
        __Ownable_init(_owner);
        __OFTAdapter_init(_delegate);

        _grantRole(DEFAULT_ADMIN_ROLE, _owner);
    }

    /**
     * @notice Sets the aggregate inbound cap in the upgrade transaction. An unset cap has limit 0 and would stop
     * every inbound transfer, so the ProxyAdmin calls this through upgradeAndCall. The owner changes it later
     * with setInboundRateLimits on AGGREGATE_INBOUND_EID.
     */
    function initializeAggregateInboundLimit(uint256 _limit, uint256 _window) external reinitializer(3) {
        if (msg.sender != ERC1967Utils.getAdmin()) revert NotProxyAdmin();
        if (_limit == 0 || _window == 0) revert EmptyAggregateInboundLimit();
        RateLimitConfig[] memory configs = new RateLimitConfig[](1);
        configs[0] = RateLimitConfig(AGGREGATE_INBOUND_EID, _limit, _window);
        _setInboundRateLimits(configs);
    }

    function _debit(
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override whenNotPaused() returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _requireLaneNotPaused(_dstEid);
        _requireAllowlisted(msg.sender);
        _checkAndUpdateOutboundRateLimit(_dstEid, _amountLD);
        return super._debit(_amountLD, _minAmountLD, _dstEid);
    }

    /// @dev Used by both `quoteSend` and `send`, so both revert for a recipient of address zero.
    function _buildMsgAndOptions(OFTSendParam calldata _sendParam, uint256 _amountLD)
        internal
        view
        virtual
        override
        returns (bytes memory message, bytes memory options)
    {
        _requireRecipient(_sendParam.to);
        return super._buildMsgAndOptions(_sendParam, _amountLD);
    }

    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused() returns (uint256 amountReceivedLD) {
        _requireLaneNotPaused(_srcEid);
        if (_isUndeliverable(_to, _amountLD, _srcEid)) return 0;
        _checkAndUpdateInboundRateLimit(_srcEid, _amountLD);
        _checkAndUpdateInboundRateLimit(AGGREGATE_INBOUND_EID, _amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, 0);
        return recipient == _to ? _amountLD : 0;
    }

    /// @dev The adapter holds the locked weETH, so the weETH contract itself cannot be the escrow.
    function setCreditRedirectConfig(CreditRedirectConfig calldata _config) public override {
        if (_config.escrow == address(innerToken)) revert InvalidCreditRedirectConfig();
        super.setCreditRedirectConfig(_config);
    }

    function setOutboundRateLimits(RateLimitConfig[] calldata _rateLimitConfigs) external onlyOwner() {
        _setOutboundRateLimits(_rateLimitConfigs);
    }

    function setInboundRateLimits(RateLimitConfig[] calldata _rateLimitConfigs) external onlyOwner() {
        _setInboundRateLimits(_rateLimitConfigs);
    }


   function pauseBridge() public onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpauseBridge() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    /// @notice Lets the UNPAUSER take PAUSER from a lost or misbehaving key without the owner timelock. It
    /// cannot grant or remove any other role. Reverts when `account` is not a pauser, so a wrong address shows.
    function revokePauser(address account) external onlyRole(UNPAUSER_ROLE) {
        if (!_revokeRole(PAUSER_ROLE, account)) revert NotPauser(account);
    }

    /**
     * @dev Overrides the role admin logic from AccessControlUpgradeable to restrict granting roles to the owner
     */
    function grantRole(bytes32 role, address account) public override onlyOwner() {
        _grantRole(role, account);
    }

    /**
     * @dev Overrides the role admin logic from AccessControlUpgradeable to restrict revoking roles to the owner
     */
    function revokeRole(bytes32 role, address account) public override onlyOwner() {
        _revokeRole(role, account);
    }

    function _checkControlRole(ControlRole role) internal view virtual override {
        bytes32[5] memory ids = [PAUSER_ROLE, UNPAUSER_ROLE, BLACKLISTER_ROLE, WHITELISTER_ROLE, MESSAGE_OPERATOR_ROLE];
        _checkRole(ids[uint256(role)]);
    }
}
