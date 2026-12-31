// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {SendParam, OFTReceipt, MessagingFee} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";
import {Origin} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/OAppUpgradeable.sol";

import {EtherfiOFTAdapterUpgradeable} from "../contracts/EtherFiOFTAdapterUpgradeable.sol";
import {OFTComposeMsgCodec} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/libs/OFTComposeMsgCodec.sol";
import {OFTControls} from "../contracts/OFTControls.sol";
import {LanePause} from "../contracts/LanePause.sol";
import {PairwiseRateLimiter} from "../contracts/PairwiseRateLimiter.sol";
import {OFTEndpointMock} from "./mock/OFTEndpointMock.sol";

contract TestWeETH is ERC20 {
    constructor() ERC20("Wrapped eETH", "weETH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract OFTControlsAdapterTest is Test {
    uint32 constant PEER_EID = 30184;
    uint32 constant PEER2_EID = 30111;
    uint256 constant AGGREGATE_LIMIT = 1_500_000 ether;
    uint256 constant LIMIT = 1_000_000 ether;
    uint256 constant WINDOW = 1 days;

    OFTEndpointMock endpoint;
    TestWeETH weETH;
    EtherfiOFTAdapterUpgradeable adapter;
    EtherfiOFTAdapterUpgradeable impl;
    ProxyAdmin proxyAdmin;

    address owner = makeAddr("owner");
    address pauser = makeAddr("pauser");
    address unpauser = makeAddr("unpauser");
    address messageOperator = makeAddr("messageOperator");
    address blacklister = makeAddr("blacklister");
    address escrow = makeAddr("escrow");
    address blockedLib = makeAddr("blockedLib");
    address user = makeAddr("user");
    address user2 = makeAddr("user2");
    bytes32 peer = bytes32(uint256(uint160(makeAddr("peer"))));

    function setUp() public {
        vm.warp(1_800_000_000);
        endpoint = new OFTEndpointMock(30101);
        weETH = new TestWeETH();
        impl = new EtherfiOFTAdapterUpgradeable(address(weETH), address(endpoint), blockedLib);
        adapter = _deployWithoutAggregate();
        proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(adapter), ERC1967Utils.ADMIN_SLOT)))));
        // same path as the upgrade batch: ProxyAdmin.upgradeAndCall sets the aggregate cap atomically
        vm.prank(owner);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(adapter)),
            address(impl),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initializeAggregateInboundLimit, (AGGREGATE_LIMIT, WINDOW))
        );

        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](2);
        limits[0] = PairwiseRateLimiter.RateLimitConfig(PEER_EID, LIMIT, WINDOW);
        limits[1] = PairwiseRateLimiter.RateLimitConfig(PEER2_EID, LIMIT, WINDOW);

        vm.startPrank(owner);
        adapter.setPeer(PEER_EID, peer);
        adapter.setPeer(PEER2_EID, peer);
        adapter.setOutboundRateLimits(limits);
        adapter.setInboundRateLimits(limits);
        adapter.grantRole(adapter.PAUSER_ROLE(), pauser);
        adapter.grantRole(adapter.UNPAUSER_ROLE(), unpauser);
        adapter.grantRole(adapter.BLACKLISTER_ROLE(), blacklister);
        adapter.grantRole(adapter.MESSAGE_OPERATOR_ROLE(), messageOperator);
        vm.stopPrank();

        weETH.mint(user, 1000 ether);
        weETH.mint(address(adapter), 5_000_000 ether); // already locked from earlier sends
    }

    function _deployWithoutAggregate() internal returns (EtherfiOFTAdapterUpgradeable) {
        return EtherfiOFTAdapterUpgradeable(address(new TransparentUpgradeableProxy(
            address(impl),
            owner,
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (owner, owner))
        )));
    }

    function _send(address from, uint256 amount, uint256 minAmount) internal returns (OFTReceipt memory receipt) {
        SendParam memory param = SendParam(PEER_EID, bytes32(uint256(uint160(from))), amount, minAmount, "", "", "");
        MessagingFee memory fee = adapter.quoteSend(param, false);
        vm.deal(from, 1 ether);
        vm.prank(from);
        weETH.approve(address(adapter), amount);
        vm.prank(from);
        (, receipt) = adapter.send{value: fee.nativeFee}(param, fee, from);
    }

    function sendExternal(address from, uint256 amount) external {
        _send(from, amount, 0);
    }

    function _receive(address to, uint256 amountLD) internal {
        _receiveFrom(PEER_EID, to, amountLD);
    }

    function _receiveFrom(uint32 srcEid, address to, uint256 amountLD) internal {
        Origin memory origin = Origin(srcEid, peer, 1);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amountLD / 1e12));
        vm.prank(address(endpoint));
        adapter.lzReceive(origin, keccak256("guid"), message, address(0), "");
    }

    function receiveExternal(address to, uint256 amount) external {
        _receive(to, amount);
    }

    function receiveFromExternal(uint32 srcEid, address to, uint256 amount) external {
        _receiveFrom(srcEid, to, amount);
    }

    function _enableBlacklistMode() internal {
        vm.startPrank(owner);
        adapter.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(adapter), escrow));
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }

    function _blacklist(address account) internal {
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(account, true);
        vm.prank(blacklister);
        adapter.setBlacklisted(params);
    }

    function test_Defaults_LockAndUnlock() public {
        OFTReceipt memory receipt = _send(user, 100 ether, 100 ether);
        assertEq(receipt.amountReceivedLD, 100 ether);
        assertEq(weETH.balanceOf(address(adapter)), 5_000_100 ether);

        _receive(user2, 40 ether);
        assertEq(weETH.balanceOf(user2), 40 ether);
        assertEq(weETH.balanceOf(address(adapter)), 5_000_060 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // aggregate inbound cap
    // ---------------------------------------------------------------------------------------------

    function test_Aggregate_SetByUpgradeAndCall() public view {
        (,, uint256 limit, uint256 window) = adapter.inboundRateLimits(adapter.AGGREGATE_INBOUND_EID());
        assertEq(limit, AGGREGATE_LIMIT);
        assertEq(window, WINDOW);
    }

    function test_Aggregate_SharedAcrossLanes() public {
        // each lane allows 1M, the shared cap 1.5M: the second lane only gets what the first left
        _receiveFrom(PEER_EID, user2, LIMIT);
        vm.expectRevert(PairwiseRateLimiter.InboundRateLimitExceeded.selector);
        this.receiveFromExternal(PEER2_EID, user2, LIMIT);
        _receiveFrom(PEER2_EID, user2, AGGREGATE_LIMIT - LIMIT);
        assertEq(weETH.balanceOf(user2), AGGREGATE_LIMIT);

        // and frees up as the window decays
        vm.warp(block.timestamp + WINDOW);
        _receiveFrom(PEER2_EID, user2, LIMIT);
    }

    function test_Aggregate_DoesNotLimitOutbound() public {
        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](1);
        limits[0] = PairwiseRateLimiter.RateLimitConfig(adapter.AGGREGATE_INBOUND_EID(), 1 ether, WINDOW);
        vm.prank(owner);
        adapter.setInboundRateLimits(limits);
        weETH.mint(user, 10 ether);
        _send(user, 10 ether, 10 ether);
        vm.expectRevert(PairwiseRateLimiter.InboundRateLimitExceeded.selector);
        this.receiveExternal(user2, 2 ether);
    }

    function test_Aggregate_UnsetBlocksInbound() public {
        // why the batch sets the cap inside upgradeAndCall: an unset cap is a limit of 0
        EtherfiOFTAdapterUpgradeable fresh = _deployWithoutAggregate();
        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](1);
        limits[0] = PairwiseRateLimiter.RateLimitConfig(PEER_EID, LIMIT, WINDOW);
        vm.startPrank(owner);
        fresh.setPeer(PEER_EID, peer);
        fresh.setInboundRateLimits(limits);
        vm.stopPrank();
        adapter = fresh;
        vm.expectRevert(PairwiseRateLimiter.InboundRateLimitExceeded.selector);
        this.receiveExternal(user2, 1 ether);
    }

    function test_Aggregate_InitializerOnlyFromProxyAdminAndOnce() public {
        EtherfiOFTAdapterUpgradeable fresh = _deployWithoutAggregate();
        vm.prank(owner);
        vm.expectRevert(EtherfiOFTAdapterUpgradeable.NotProxyAdmin.selector);
        fresh.initializeAggregateInboundLimit(1, 1);

        vm.prank(owner);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(adapter)),
            address(impl),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initializeAggregateInboundLimit, (1, 1))
        );
    }

    function test_Aggregate_InitializerRefusesEmptyValues() public {
        EtherfiOFTAdapterUpgradeable fresh = _deployWithoutAggregate();
        ProxyAdmin freshAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(fresh), ERC1967Utils.ADMIN_SLOT)))));
        vm.startPrank(owner);
        vm.expectRevert(EtherfiOFTAdapterUpgradeable.EmptyAggregateInboundLimit.selector);
        freshAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(fresh)),
            address(impl),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initializeAggregateInboundLimit, (0, WINDOW))
        );
        vm.expectRevert(EtherfiOFTAdapterUpgradeable.EmptyAggregateInboundLimit.selector);
        freshAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(fresh)),
            address(impl),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initializeAggregateInboundLimit, (AGGREGATE_LIMIT, 0))
        );
        vm.stopPrank();
    }

    function _key0() internal view returns (bytes32 inbound, bytes32 outbound) {
        uint32 key = adapter.AGGREGATE_INBOUND_EID();
        (uint256 a, uint256 b, uint256 c, uint256 d) = adapter.inboundRateLimits(key);
        inbound = keccak256(abi.encode(a, b, c, d));
        (a, b, c, d) = adapter.outboundRateLimits(key);
        outbound = keccak256(abi.encode(a, b, c, d));
    }

    function test_Aggregate_LaneSettersNeverTouchKeyZero() public {
        (bytes32 inBefore, bytes32 outBefore) = _key0();
        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](2);
        limits[0] = PairwiseRateLimiter.RateLimitConfig(PEER_EID, 7 ether, 1 hours);
        limits[1] = PairwiseRateLimiter.RateLimitConfig(30999, 7 ether, 1 hours);
        vm.startPrank(owner);
        adapter.setInboundRateLimits(limits);
        adapter.setOutboundRateLimits(limits);
        vm.stopPrank();
        (bytes32 inAfter, bytes32 outAfter) = _key0();
        assertEq(inAfter, inBefore, "lane setter changed the aggregate inbound bucket");
        assertEq(outAfter, outBefore, "lane setter changed outbound key 0");
    }

    function test_Aggregate_OutboundKeyZeroIsNeverConsulted() public {
        // outbound key 0 has no limit, which would block any amount if something checked it
        (,, uint256 outboundKeyZeroLimit, ) = adapter.outboundRateLimits(adapter.AGGREGATE_INBOUND_EID());
        assertEq(outboundKeyZeroLimit, 0);
        (bytes32 inBefore, bytes32 outBefore) = _key0();
        _send(user, 10 ether, 10 ether);
        (bytes32 inAfter, bytes32 outAfter) = _key0();
        assertEq(inAfter, inBefore, "a send touched the aggregate inbound bucket");
        assertEq(outAfter, outBefore, "a send touched outbound key 0");
    }

    function test_Aggregate_LaneCheckOnlyMovesItsOwnLaneAndTheAggregate() public {
        uint32 key = adapter.AGGREGATE_INBOUND_EID();
        _receiveFrom(PEER_EID, user2, 3 ether);
        (uint256 laneInFlight, ) = adapter.getAmountCanBeReceived(PEER_EID);
        (uint256 otherInFlight, ) = adapter.getAmountCanBeReceived(PEER2_EID);
        (uint256 aggregateInFlight, ) = adapter.getAmountCanBeReceived(key);
        assertEq(laneInFlight, 3 ether);
        assertEq(otherInFlight, 0);
        assertEq(aggregateInFlight, 3 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // allowlist, roles and pauses
    // ---------------------------------------------------------------------------------------------

    function test_Blacklist_SenderCannotBridge() public {
        _enableBlacklistMode();
        _blacklist(user);
        vm.expectRevert();
        this.sendExternal(user, 1 ether);
    }

    function test_CreditRedirect_BlockedRecipientGetsEscrow() public {
        _enableBlacklistMode();
        _blacklist(user2);
        _receive(user2, 25 ether);
        assertEq(weETH.balanceOf(user2), 0);
        assertEq(weETH.balanceOf(escrow), 25 ether);
    }

    function test_CreditRedirect_EscrowCannotBeTheAdapterOrTheLockedToken() public {
        vm.startPrank(owner);
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        adapter.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(adapter), address(adapter)));
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        adapter.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(adapter), address(weETH)));
        vm.stopPrank();
    }

    function test_CreditRedirect_OnlyOwnerSetsConfig() public {
        vm.prank(blacklister);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, blacklister));
        adapter.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(adapter), escrow));
    }

    function test_Roles_UseAccessControl() public {
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user, true);
        bytes32 role = adapter.BLACKLISTER_ROLE();
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, user, role));
        adapter.setBlacklisted(params);
    }

    function test_GlobalPause_StillWorks() public {
        vm.prank(pauser);
        adapter.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.sendExternal(user, 1 ether);
        vm.prank(unpauser);
        adapter.unpauseBridge();
        _send(user, 1 ether, 1 ether);
    }

    function test_LanePause_BlocksOnlyThatLane() public {
        vm.prank(pauser);
        adapter.setLanePaused(PEER_EID, true);

        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.sendExternal(user, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.receiveExternal(user2, 1 ether);

        vm.prank(unpauser);
        adapter.setLanePaused(PEER_EID, false);
        _send(user, 1 ether, 1 ether);
    }

    function test_MessageOperator_OnlyRoleHolder() public {
        bytes32 role = adapter.MESSAGE_OPERATOR_ROLE();
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, owner, role));
        adapter.nilify(PEER_EID, peer, 1, bytes32("hash"));

        vm.prank(messageOperator);
        adapter.nilify(PEER_EID, peer, 1, bytes32("hash"));
        assertEq(
            endpoint.lastChannelCall(),
            abi.encodeCall(OFTEndpointMock.nilify, (address(adapter), PEER_EID, peer, 1, bytes32("hash")))
        );
    }

    function test_RevokePauser_RemovesPauserOnly() public {
        bytes32 pauserRole = adapter.PAUSER_ROLE();
        address other = makeAddr("otherPauser");
        vm.startPrank(owner);
        adapter.grantRole(pauserRole, other);
        adapter.grantRole(adapter.BLACKLISTER_ROLE(), pauser);
        vm.stopPrank();

        vm.prank(unpauser);
        vm.expectEmit(address(adapter));
        emit IAccessControl.RoleRevoked(pauserRole, pauser, unpauser);
        adapter.revokePauser(pauser);

        assertFalse(adapter.hasRole(pauserRole, pauser), "pauser kept PAUSER");
        assertTrue(adapter.hasRole(adapter.BLACKLISTER_ROLE(), pauser), "other role of the revoked account");
        assertTrue(adapter.hasRole(pauserRole, other), "other pauser");
        assertTrue(adapter.hasRole(adapter.UNPAUSER_ROLE(), unpauser), "unpauser");
        assertTrue(adapter.hasRole(adapter.BLACKLISTER_ROLE(), blacklister), "blacklister");
        assertTrue(adapter.hasRole(adapter.MESSAGE_OPERATOR_ROLE(), messageOperator), "message operator");
        assertTrue(adapter.hasRole(adapter.DEFAULT_ADMIN_ROLE(), owner), "admin");

        vm.startPrank(pauser);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, pauser, pauserRole));
        adapter.pauseBridge();
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, pauser, pauserRole));
        adapter.setLanePaused(PEER_EID, true);
        vm.stopPrank();
    }

    function test_RevokePauser_NonPauserReverts() public {
        vm.prank(unpauser);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.NotPauser.selector, user));
        adapter.revokePauser(user);
    }

    function test_RevokePauser_OnlyUnpauser() public {
        bytes32 role = adapter.UNPAUSER_ROLE();
        address[4] memory callers = [pauser, owner, blacklister, user];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], role));
            adapter.revokePauser(pauser);
        }
        assertTrue(adapter.hasRole(adapter.PAUSER_ROLE(), pauser));
    }

    function test_BlockPathway_SetsBlockedLibAsTheOApp() public {
        assertEq(adapter.BLOCKED_LIB(), blockedLib);
        vm.prank(unpauser);
        adapter.blockPathway(PEER_EID);
        assertEq(endpoint.getSendLibrary(address(adapter), PEER_EID), blockedLib);
        (address lib, bool isDefault) = endpoint.getReceiveLibrary(address(adapter), PEER_EID);
        assertEq(lib, blockedLib);
        assertFalse(isDefault);
        assertEq(endpoint.lastGracePeriod(), 0);
    }

    function test_BlockPathway_OnlyUnpauser() public {
        bytes32 role = adapter.UNPAUSER_ROLE();
        address[4] memory callers = [pauser, owner, messageOperator, user];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], role));
            adapter.blockPathway(PEER_EID);
        }
        assertEq(endpoint.libraryCalls(), 0);
    }

    function test_Constructor_RejectsZeroBlockedLib() public {
        vm.expectRevert(OFTControls.ZeroBlockedLib.selector);
        new EtherfiOFTAdapterUpgradeable(address(weETH), address(endpoint), address(0));
    }

    // ---------------------------------------------------------------------------------------------
    // address zero recipient
    // ---------------------------------------------------------------------------------------------

    function test_ZeroRecipient_SendAndQuoteRevert() public {
        vm.prank(user);
        weETH.approve(address(adapter), 1 ether);

        // The last value is not empty, but its low 20 bytes are, which is all an EVM destination reads.
        bytes32[2] memory recipients = [bytes32(0), bytes32(uint256(1) << 160)];
        for (uint256 i = 0; i < recipients.length; i++) {
            SendParam memory param = SendParam(PEER_EID, recipients[i], 1 ether, 0, "", "", "");
            vm.expectRevert(OFTControls.ZeroRecipient.selector);
            adapter.quoteSend(param, false);

            vm.prank(user);
            vm.expectRevert(OFTControls.ZeroRecipient.selector);
            adapter.send(param, MessagingFee(0, 0), user);
        }
        assertEq(weETH.balanceOf(user), 1000 ether);
    }

    function test_ZeroRecipient_InboundCompletesWithoutCredit() public {
        (, uint256 receivableBefore) = adapter.getAmountCanBeReceived(PEER_EID);

        vm.expectEmit(true, false, false, true, address(adapter));
        emit OFTControls.UndeliverableCredit(PEER_EID, 25 ether);
        _receive(address(0), 25 ether);

        assertEq(weETH.balanceOf(address(adapter)), 5_000_000 ether);
        (, uint256 receivableAfter) = adapter.getAmountCanBeReceived(PEER_EID);
        assertEq(receivableAfter, receivableBefore, "a skipped credit used the rate limit");
    }

    function test_ZeroRecipient_ComposedInboundCompletesWithNothingToSpend() public {
        bytes memory message =
            abi.encodePacked(bytes32(0), uint64(25 ether / 1e12), bytes32(uint256(uint160(user))), hex"01");
        vm.prank(address(endpoint));
        adapter.lzReceive(Origin(PEER_EID, peer, 1), keccak256("guid"), message, address(0), "");

        assertEq(weETH.balanceOf(address(adapter)), 5_000_000 ether);
        assertEq(endpoint.lastComposeTo(), address(0));
        bytes memory composeMsg = abi.encodePacked(bytes32(uint256(uint160(user))), hex"01");
        assertEq(endpoint.lastComposeMessage(), OFTComposeMsgCodec.encode(1, PEER_EID, 0, composeMsg));
    }

    function test_ZeroRecipient_InboundStillStopsWhilePaused() public {
        vm.prank(pauser);
        adapter.setLanePaused(PEER_EID, true);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.receiveExternal(address(0), 1 ether);

        vm.prank(pauser);
        adapter.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.receiveExternal(address(0), 1 ether);
    }
}
