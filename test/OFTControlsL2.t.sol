// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {EnumerableRoles} from "solady/src/auth/EnumerableRoles.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {SendParam, OFTReceipt, MessagingFee} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";
import {OFTComposeMsgCodec} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/libs/OFTComposeMsgCodec.sol";
import {Origin} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/OAppUpgradeable.sol";

import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {OFTControls} from "../contracts/OFTControls.sol";
import {LanePause} from "../contracts/LanePause.sol";
import {PairwiseRateLimiter} from "../contracts/PairwiseRateLimiter.sol";
import {OFTEndpointMock} from "./mock/OFTEndpointMock.sol";
import {OFTControlsL2Base} from "./base/OFTControlsL2Base.sol";

contract OFTControlsL2Test is OFTControlsL2Base {
    // ---------------------------------------------------------------------------------------------
    // defaults: controls are off, existing flows are unchanged
    // ---------------------------------------------------------------------------------------------

    function test_Defaults_ControlsOff() public view {
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Open));
        assertFalse(oft.isLanePaused(PEER_EID));
        assertFalse(oft.paused());
        ICreditRedirect.CreditRedirectConfig memory config = oft.creditRedirectConfig();
        assertEq(config.allowlist, address(0));
        assertEq(config.escrow, address(0));
        assertTrue(oft.isAllowlisted(user));
    }

    function test_Defaults_SendBurnsAndReceiveMints() public {
        OFTReceipt memory receipt = _send(user, 100 ether, 100 ether);
        assertEq(receipt.amountSentLD, 100 ether);
        assertEq(receipt.amountReceivedLD, 100 ether);
        assertEq(oft.balanceOf(user), 900 ether);
        assertEq(oft.totalSupply(), 900 ether);

        _receive(user2, 40 ether);
        assertEq(oft.balanceOf(user2), 40 ether);
    }

    function test_Defaults_ExistingRateLimitStillEnforced() public {
        vm.prank(minter);
        oft.mint(user, LIMIT);
        vm.expectRevert(PairwiseRateLimiter.OutboundRateLimitExceeded.selector);
        this.sendExternal(user, LIMIT + 1 ether);
    }


    function test_RateLimitStorageSlotsUnchanged() public view {
        // The two rate limit mappings must stay at sequential slots 0 and 1 for existing proxies.
        bytes32 outSlot = keccak256(abi.encode(PEER_EID, uint256(0)));
        bytes32 inSlot = keccak256(abi.encode(PEER_EID, uint256(1)));
        assertEq(uint256(vm.load(address(oft), bytes32(uint256(outSlot) + 2))), LIMIT);
        assertEq(uint256(vm.load(address(oft), bytes32(uint256(inSlot) + 2))), LIMIT);
    }

    // ---------------------------------------------------------------------------------------------
    // blacklist / whitelist
    // ---------------------------------------------------------------------------------------------

    function test_Blacklist_ModeNeedsCreditRedirect() public {
        vm.startPrank(owner);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();
    }

    function test_AllowlistMode_OnlyOwner() public {
        vm.prank(blacklister);
        vm.expectRevert();
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Open);
    }

    function test_Blacklist_OnlyBlacklisterRole() public {
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user, true);
        vm.prank(user);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setBlacklisted(params);
    }

    function test_Blacklist_EntriesDoNothingWhileOpen() public {
        _blacklist(user2);
        assertTrue(oft.isBlacklisted(user2));
        assertTrue(oft.isAllowlisted(user2));
        vm.prank(user);
        oft.transfer(user2, 1 ether);
    }

    function test_Blacklist_BlocksTransferMintAndSend() public {
        _blacklist(user2);
        _enableBlacklistMode();

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(IAllowlist.NotAllowlisted.selector, user2, IAllowlist.AllowlistMode.Blacklist));
        oft.transfer(user2, 1 ether);

        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(IAllowlist.NotAllowlisted.selector, user2, IAllowlist.AllowlistMode.Blacklist));
        oft.mint(user2, 1 ether);

        // a blacklisted holder cannot move tokens or bridge them out
        vm.prank(minter);
        oft.mint(user, 1 ether);
        _blacklist(user);
        vm.prank(user);
        vm.expectRevert();
        oft.transfer(user2, 1 ether);
        vm.expectRevert();
        this.sendExternal(user, 1 ether);
    }

    /// @dev The allowlist checks the sender and the recipient of a transfer, not the caller of `transferFrom`.
    function test_Blacklist_ListedSpenderStillMovesTokensBetweenUnlistedAddresses() public {
        address third = makeAddr("third");
        _enableBlacklistMode();
        vm.prank(user);
        oft.approve(user2, 10 ether);
        _blacklist(user2);

        vm.prank(user2);
        oft.transferFrom(user, third, 1 ether);
        assertEq(oft.balanceOf(third), 1 ether);

        // the listed spender cannot be the recipient
        vm.prank(user2);
        vm.expectRevert(abi.encodeWithSelector(IAllowlist.NotAllowlisted.selector, user2, IAllowlist.AllowlistMode.Blacklist));
        oft.transferFrom(user, user2, 1 ether);
    }

    function test_Blacklist_UnblacklistRestoresAccess() public {
        _enableBlacklistMode();
        _blacklist(user2);

        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user2, false);
        vm.prank(blacklister);
        oft.setBlacklisted(params);

        vm.prank(user);
        oft.transfer(user2, 1 ether);
        assertEq(oft.balanceOf(user2), 1 ether);
    }

    function test_Whitelist_OnlyWhitelistedMove() public {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), escrow));
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();

        vm.prank(user);
        vm.expectRevert();
        oft.transfer(user2, 1 ether);

        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](2);
        params[0] = IAllowlist.SetAllowlistParam(user, true);
        params[1] = IAllowlist.SetAllowlistParam(user2, true);
        vm.prank(whitelister);
        oft.setWhitelisted(params);

        vm.prank(user);
        oft.transfer(user2, 1 ether);
        assertEq(oft.balanceOf(user2), 1 ether);
    }

    function test_CreditRedirect_BlockedRecipientGoesToEscrow() public {
        _enableBlacklistMode();
        _blacklist(user2);

        vm.expectEmit(true, true, false, true, address(oft));
        emit ICreditRedirect.CreditRedirected(user2, escrow, 25 ether);
        _receive(user2, 25 ether);

        assertEq(oft.balanceOf(user2), 0);
        assertEq(oft.balanceOf(escrow), 25 ether);
        assertEq(oft.totalSupply(), 1025 ether);
    }

    function test_CreditRedirect_EscrowCannotBeClearedWhileEnforced() public {
        _enableBlacklistMode();
        vm.prank(owner);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(0), address(0)));
    }

    function test_CreditRedirect_ConfigNeedsBothFields() public {
        vm.startPrank(owner);
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), address(0)));
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(0), escrow));
        vm.stopPrank();
    }

    function test_CreditRedirect_AllowlistMustBeTheTokenItself() public {
        address[2] memory others = [makeAddr("noCode"), address(new EtherfiOFTUpgradeable(address(endpoint), blockedLib))];
        for (uint256 i = 0; i < others.length; i++) {
            vm.prank(owner);
            vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
            oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(others[i], escrow));
        }
    }

    function test_CreditRedirect_CanBeClearedWhileOpen() public {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), escrow));
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(0), address(0)));
        vm.stopPrank();
        assertEq(oft.creditRedirectConfig().escrow, address(0));
        assertEq(oft.creditRedirectConfig().allowlist, address(0));
    }

    function test_CreditRedirect_EscrowCannotBeTheTokenItself() public {
        vm.prank(owner);
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), address(oft)));
    }

    function test_CreditRedirect_OnlyOwnerSetsConfig() public {
        vm.prank(blacklister);
        vm.expectRevert();
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), escrow));
    }

    function test_CreditRedirect_AllowedRecipientIsCreditedDirectly() public {
        _enableBlacklistMode();
        _receive(user2, 5 ether);
        assertEq(oft.balanceOf(user2), 5 ether);
        assertEq(oft.balanceOf(escrow), 0);
    }

    // ---------------------------------------------------------------------------------------------
    // pauses
    // ---------------------------------------------------------------------------------------------

    function test_GlobalPause_StillWorks() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.sendExternal(user, 1 ether);
        vm.prank(unpauser);
        oft.unpauseBridge();
        _send(user, 1 ether, 1 ether);
    }

    function test_LanePause_BlocksOnlyThatLane() public {
        vm.prank(pauser);
        oft.setLanePaused(PEER_EID, true);
        assertTrue(oft.isLanePaused(PEER_EID));

        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.sendExternal(user, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.receiveExternal(user2, 1 ether);

        // an unrelated lane keeps working
        assertFalse(oft.isLanePaused(30102));

        vm.prank(unpauser);
        oft.setLanePaused(PEER_EID, false);
        _send(user, 1 ether, 1 ether);
    }

    function test_LanePause_RolesAreSplit() public {
        vm.prank(unpauser);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setLanePaused(PEER_EID, true);

        vm.prank(pauser);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setLanePaused(PEER_EID, false);
    }

    function test_LanePause_SameStateDoesNothing() public {
        vm.recordLogs();
        vm.prank(unpauser);
        oft.setLanePaused(PEER_EID, false);
        assertEq(vm.getRecordedLogs().length, 0, "unpausing an open lane emitted an event");
        assertFalse(oft.isLanePaused(PEER_EID));

        vm.startPrank(pauser);
        oft.setLanePaused(PEER_EID, true);
        vm.recordLogs();
        oft.setLanePaused(PEER_EID, true);
        vm.stopPrank();
        assertEq(vm.getRecordedLogs().length, 0, "pausing a paused lane emitted an event");
        assertTrue(oft.isLanePaused(PEER_EID));
    }

    function test_LanePause_SameStateStillNeedsTheRole() public {
        vm.startPrank(user);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setLanePaused(PEER_EID, false);
        vm.stopPrank();
        vm.prank(pauser);
        oft.setLanePaused(PEER_EID, true);
        vm.prank(user);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setLanePaused(PEER_EID, true);
    }

    function test_LanePause_StorageSlotIsTheSharedNamespace() public {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("etherfi.storage.LanePause")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, 0x577f33f768867bf7be7ab5578f7e38d2935e0b65c888fda3acd8a5012107ba00);
        vm.prank(pauser);
        oft.setLanePaused(PEER_EID, true);
        assertEq(uint256(vm.load(address(oft), keccak256(abi.encode(PEER_EID, slot)))), 1);
    }

    function test_GlobalPause_StopsSyncPoolMint() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.prank(minter);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        oft.mint(user, 1 ether);

        vm.prank(unpauser);
        oft.unpauseBridge();
        vm.prank(minter);
        oft.mint(user, 1 ether);
        assertEq(oft.balanceOf(user), 1001 ether);
    }

    function test_LanePause_DoesNotStopMint() public {
        vm.prank(pauser);
        oft.setLanePaused(PEER_EID, true);
        vm.prank(minter);
        oft.mint(user, 1 ether);
        assertEq(oft.balanceOf(user), 1001 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // message operator: clear, nilify, burn
    // ---------------------------------------------------------------------------------------------

    function test_MessageOperator_CallsReachTheEndpointAsTheOApp() public {
        Origin memory origin = Origin(PEER_EID, peer, 7);
        vm.startPrank(messageOperator);
        oft.clear(origin, bytes32("guid"), hex"beef");
        assertEq(
            endpoint.lastChannelCall(),
            abi.encodeCall(OFTEndpointMock.clear, (address(oft), origin, bytes32("guid"), hex"beef"))
        );
        oft.nilify(PEER_EID, peer, 7, bytes32("hash"));
        assertEq(
            endpoint.lastChannelCall(),
            abi.encodeCall(OFTEndpointMock.nilify, (address(oft), PEER_EID, peer, 7, bytes32("hash")))
        );
        oft.burn(PEER_EID, peer, 7, bytes32("hash"));
        assertEq(
            endpoint.lastChannelCall(),
            abi.encodeCall(OFTEndpointMock.burn, (address(oft), PEER_EID, peer, 7, bytes32("hash")))
        );
        vm.stopPrank();
    }

    function test_MessageOperator_OnlyRoleHolder() public {
        Origin memory origin = Origin(PEER_EID, peer, 7);
        address[3] memory others = [owner, pauser, user];
        for (uint256 i = 0; i < others.length; i++) {
            vm.startPrank(others[i]);
            vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
            oft.clear(origin, bytes32("guid"), hex"beef");
            vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
            oft.nilify(PEER_EID, peer, 7, bytes32("hash"));
            vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
            oft.burn(PEER_EID, peer, 7, bytes32("hash"));
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------------------------------------
    // enumerable lists
    // ---------------------------------------------------------------------------------------------

    function test_Allowlist_ListsAreEnumerable() public {
        _blacklist(user);
        _blacklist(user2);
        assertEq(oft.blacklistedCount(), 2);
        address[] memory listed = oft.getBlacklist(0, 10);
        assertEq(listed.length, 2);
        assertEq(listed[0], user);
        assertEq(listed[1], user2);

        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user, true);
        vm.prank(whitelister);
        oft.setWhitelisted(params);
        assertEq(oft.whitelistedCount(), 1);
        assertEq(oft.getWhitelist(0, 10)[0], user);
    }

    function test_Allowlist_DoubleEntryReverts() public {
        _blacklist(user);
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user, true);
        vm.prank(blacklister);
        vm.expectRevert(abi.encodeWithSelector(IAllowlist.AllowlistStateIdempotent.selector, user, true));
        oft.setBlacklisted(params);
    }

    // ---------------------------------------------------------------------------------------------
    // UNPAUSER: revoke a pauser, block a pathway
    // ---------------------------------------------------------------------------------------------

    function test_RevokePauser_RemovesPauserOnly() public {
        address other = makeAddr("otherPauser");
        vm.startPrank(owner);
        oft.setRole(other, oft.PAUSER_ROLE(), true);
        oft.setRole(pauser, MESSAGE_OPERATOR_ROLE, true);
        vm.stopPrank();

        vm.prank(unpauser);
        oft.revokePauser(pauser);

        assertFalse(oft.hasRole(pauser, oft.PAUSER_ROLE()), "pauser kept PAUSER");
        assertTrue(oft.hasRole(pauser, MESSAGE_OPERATOR_ROLE), "other role of the revoked account");
        assertTrue(oft.hasRole(other, oft.PAUSER_ROLE()), "other pauser");
        assertTrue(oft.hasRole(unpauser, oft.UNPAUSER_ROLE()), "unpauser");
        assertTrue(oft.hasRole(minter, oft.MINTER_ROLE()), "minter");
        assertTrue(oft.hasRole(blacklister, BLACKLISTER_ROLE), "blacklister");
        assertTrue(oft.hasRole(whitelister, WHITELISTER_ROLE), "whitelister");
        assertTrue(oft.hasRole(messageOperator, MESSAGE_OPERATOR_ROLE), "message operator");
        assertEq(oft.roleHolders(oft.PAUSER_ROLE()).length, 1, "pauser count");

        vm.startPrank(pauser);
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.pauseBridge();
        vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
        oft.setLanePaused(PEER_EID, true);
        vm.stopPrank();
    }

    function test_RevokePauser_NonPauserReverts() public {
        vm.prank(unpauser);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.NotPauser.selector, user));
        oft.revokePauser(user);
    }

    function test_RevokePauser_OnlyUnpauser() public {
        address[4] memory callers = [pauser, owner, blacklister, user];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
            oft.revokePauser(pauser);
        }
        assertTrue(oft.hasRole(pauser, oft.PAUSER_ROLE()));
    }

    /// @dev skip stays with the LayerZero delegate, which calls the endpoint directly.
    function test_MessageOperator_HasNoSkip() public {
        vm.prank(messageOperator);
        (bool ok, ) = address(oft).call(abi.encodeWithSignature("skip(uint32,bytes32,uint64)", PEER_EID, peer, 7));
        assertFalse(ok);
    }

    function _assertBlocked() internal view {
        assertEq(endpoint.getSendLibrary(address(oft), PEER_EID), blockedLib, "send library");
        (address lib, bool isDefault) = endpoint.getReceiveLibrary(address(oft), PEER_EID);
        assertEq(lib, blockedLib, "receive library");
        assertFalse(isDefault, "receive library is the default");
    }

    function test_BlockPathway_SetsBlockedLibAsTheOApp() public {
        assertEq(oft.BLOCKED_LIB(), blockedLib);
        vm.prank(unpauser);
        oft.blockPathway(PEER_EID);
        _assertBlocked();
        assertEq(endpoint.lastGracePeriod(), 0);
        assertEq(endpoint.libraryCalls(), 2);
    }

    function test_BlockPathway_OneSideAlreadyBlocked() public {
        vm.prank(address(oft));
        endpoint.setSendLibrary(address(oft), PEER_EID, blockedLib);
        vm.prank(unpauser);
        oft.blockPathway(PEER_EID);
        _assertBlocked();
        assertEq(endpoint.libraryCalls(), 2, "only the receive side changed");
    }

    function test_BlockPathway_ReceiveSideAlreadyBlocked() public {
        vm.prank(address(oft));
        endpoint.setReceiveLibrary(address(oft), PEER_EID, blockedLib, 0);
        vm.prank(unpauser);
        oft.blockPathway(PEER_EID);
        _assertBlocked();
        assertEq(endpoint.libraryCalls(), 2, "only the send side changed");
    }

    function test_BlockPathway_TwiceDoesNothing() public {
        vm.startPrank(unpauser);
        oft.blockPathway(PEER_EID);
        oft.blockPathway(PEER_EID);
        vm.stopPrank();
        assertEq(endpoint.libraryCalls(), 2);
    }

    /// @dev A library the OApp pinned itself is replaced too, not only the default.
    function test_BlockPathway_ReplacesPinnedLibraries() public {
        vm.startPrank(address(oft));
        endpoint.setSendLibrary(address(oft), PEER_EID, makeAddr("send302"));
        endpoint.setReceiveLibrary(address(oft), PEER_EID, makeAddr("receive302"), 0);
        vm.stopPrank();
        vm.prank(unpauser);
        oft.blockPathway(PEER_EID);
        _assertBlocked();
    }

    function test_BlockPathway_OnlyUnpauser() public {
        address[4] memory callers = [pauser, owner, messageOperator, user];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(EnumerableRoles.EnumerableRolesUnauthorized.selector);
            oft.blockPathway(PEER_EID);
        }
        assertEq(endpoint.libraryCalls(), 0);
    }

    function test_Constructor_RejectsZeroBlockedLib() public {
        vm.expectRevert(OFTControls.ZeroBlockedLib.selector);
        new EtherfiOFTUpgradeable(address(endpoint), address(0));
    }

    // ---------------------------------------------------------------------------------------------
    // address zero recipient
    // ---------------------------------------------------------------------------------------------

    function test_ZeroRecipient_SendAndQuoteRevert() public {
        // The last value is not empty, but its low 20 bytes are, which is all an EVM destination reads.
        bytes32[2] memory recipients = [bytes32(0), bytes32(uint256(1) << 160)];
        for (uint256 i = 0; i < recipients.length; i++) {
            SendParam memory param = SendParam(PEER_EID, recipients[i], 1 ether, 0, "", "", "");
            vm.expectRevert(OFTControls.ZeroRecipient.selector);
            oft.quoteSend(param, false);

            vm.prank(user);
            vm.expectRevert(OFTControls.ZeroRecipient.selector);
            oft.send(param, MessagingFee(0, 0), user);
        }
        assertEq(oft.balanceOf(user), 1000 ether);
    }

    function test_ZeroRecipient_InboundCompletesWithoutCredit() public {
        (, uint256 receivableBefore) = oft.getAmountCanBeReceived(PEER_EID);

        vm.expectEmit(true, false, false, true, address(oft));
        emit OFTControls.UndeliverableCredit(PEER_EID, 25 ether);
        _receive(address(0), 25 ether);

        assertEq(oft.totalSupply(), 1000 ether);
        (, uint256 receivableAfter) = oft.getAmountCanBeReceived(PEER_EID);
        assertEq(receivableAfter, receivableBefore, "a skipped credit used the rate limit");
    }

    function test_ZeroRecipient_ComposedInboundCompletesWithNothingToSpend() public {
        bytes memory message =
            abi.encodePacked(bytes32(0), uint64(25 ether / 1e12), bytes32(uint256(uint160(user))), hex"01");
        vm.prank(address(endpoint));
        oft.lzReceive(Origin(PEER_EID, peer, 1), keccak256("guid"), message, address(0), "");

        assertEq(oft.totalSupply(), 1000 ether);
        assertEq(endpoint.lastComposeTo(), address(0));
        bytes memory composeMsg = abi.encodePacked(bytes32(uint256(uint160(user))), hex"01");
        assertEq(endpoint.lastComposeMessage(), OFTComposeMsgCodec.encode(1, PEER_EID, 0, composeMsg));
    }

    function test_ZeroRecipient_InboundStillStopsWhilePaused() public {
        vm.prank(pauser);
        oft.setLanePaused(PEER_EID, true);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, PEER_EID));
        this.receiveExternal(address(0), 1 ether);

        vm.prank(pauser);
        oft.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.receiveExternal(address(0), 1 ether);
    }
}
