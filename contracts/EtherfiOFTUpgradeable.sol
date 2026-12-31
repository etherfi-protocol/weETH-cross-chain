// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {EnumerableRoles} from "solady/src/auth/EnumerableRoles.sol";

import {OFTUpgradeable} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/OFTUpgradeable.sol";
import {SendParam as OFTSendParam} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";
import {IMintableERC20} from "../interfaces/IMintableERC20.sol";
import {PairwiseRateLimiter} from "./PairwiseRateLimiter.sol";
import {OFTControls} from "./OFTControls.sol";

/**
 * @title Etherfi mintable upgradeable OFT token
 * @dev Extends MintableOFTUpgradeable with pausing and rate limiting functionality.
 * OFTControls adds the lane pause, allowlist, credit redirect and message operator calls.
 */
contract EtherfiOFTUpgradeable is OFTUpgradeable, EnumerableRoles, PausableUpgradeable, PairwiseRateLimiter, OFTControls, IMintableERC20 {
    uint256 public constant MINTER_ROLE = 1;
    uint256 public constant PAUSER_ROLE = 2;
    uint256 public constant UNPAUSER_ROLE = 3;
    uint256 internal constant BLACKLISTER_ROLE = 4;
    uint256 internal constant WHITELISTER_ROLE = 5;
    uint256 internal constant MESSAGE_OPERATOR_ROLE = 6;

    /**
     * @dev Constructor for MintableOFT
     * @param endpoint The layer zero endpoint address
     * @param blockedLib LayerZero's BlockedMessageLib on this chain, used by `blockPathway`
     */
    constructor(address endpoint, address blockedLib) OFTUpgradeable(endpoint) OFTControls(blockedLib) {
        _disableInitializers();
    }

    /**
     * @dev Initializes the contract
     * @param name The name of the token
     * @param symbol The symbol of the token
     * @param owner The owner of the token
     */
    function initialize(string memory name, string memory symbol, address owner) external virtual initializer {
        __OFT_init(name, symbol, owner);
        __Ownable_init(owner);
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
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, 0);
        return recipient == _to ? _amountLD : 0;
    }

    /**
     * @notice Mint function that can only be called by a minter
     * @dev Used by the SyncPool contract in the native minting flow. Stops while the bridge is paused.
     * @param _account The account to mint the tokens to
     * @param _amount The amount of tokens to mint
     */
    function mint(address _account, uint256 _amount) external onlyRole(MINTER_ROLE) whenNotPaused() {
        _requireAllowlisted(_account);
        _mint(_account, _amount);
    }

    /// @dev Holder-to-holder transfers need both sides allowlisted. Mint and burn skip the check: the paths
    /// that mint or burn (`mint`, `_debit`, `_credit`) check the allowlist themselves.
    function _update(address from, address to, uint256 value) internal virtual override {
        if (from != address(0) && to != address(0)) {
            _requireAllowlisted(from);
            _requireAllowlisted(to);
        }
        super._update(from, to, value);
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
        if (!hasRole(account, PAUSER_ROLE)) revert NotPauser(account);
        _setRole(account, PAUSER_ROLE, false);
    }

    /**
     * @dev Sets the status of `role` of `holder` to `active`.
     * Only the owner can set roles.
     */
    function setRole(address holder, uint256 role, bool active) public payable override {
        if (msg.sender != owner()) revert EnumerableRolesUnauthorized();
        super._setRole(holder, role, active);
    }

    function _checkControlRole(ControlRole role) internal view virtual override {
        uint256[5] memory ids = [PAUSER_ROLE, UNPAUSER_ROLE, BLACKLISTER_ROLE, WHITELISTER_ROLE, MESSAGE_OPERATOR_ROLE];
        if (!hasRole(msg.sender, ids[uint256(role)])) revert EnumerableRolesUnauthorized();
    }

    function updateTokenSymbol(string memory name_, string memory symbol_) external onlyOwner() {
        ERC20Storage storage $ = getERC20Storage();
        $._name = name_;
        $._symbol = symbol_;
    }

    function getERC20Storage() internal pure returns (ERC20Storage storage $) {
        bytes32 ERC20StorageLocation = 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00;
        assembly {
            $.slot := ERC20StorageLocation
        }
    }
}
