// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Origin} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/OAppUpgradeable.sol";
import {EnumerableRoles} from "solady/src/auth/EnumerableRoles.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {SendParam, OFTReceipt} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";

import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {OFTControls} from "../contracts/OFTControls.sol";
import {PairwiseRateLimiter} from "../contracts/PairwiseRateLimiter.sol";
import {OFTControlsL2Base} from "./base/OFTControlsL2Base.sol";

/// @notice Tries to abuse each new control. Every test is an attack that must fail or stay bounded.
contract OFTControlsAttacksTest is OFTControlsL2Base {
    address attacker = makeAddr("attacker");
    address accomplice = makeAddr("accomplice");

    // ---------------------------------------------------------------------------------------------
    // access control
    // ---------------------------------------------------------------------------------------------

    function _setParams(address who, bool enabled) internal pure returns (IAllowlist.SetAllowlistParam[] memory params) {
        params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(who, enabled);
    }

    function _rateConfig() internal pure returns (PairwiseRateLimiter.RateLimitConfig[] memory cfg) {
        cfg = new PairwiseRateLimiter.RateLimitConfig[](1);
        cfg[0] = PairwiseRateLimiter.RateLimitConfig(PEER_EID, type(uint128).max, 1);
    }

    /// @dev One entry per privileged function a stranger must never reach.
    function _privilegedCalls() internal view returns (bytes[] memory calls) {
        calls = new bytes[](20);
        uint256 n;
        calls[n++] = abi.encodeCall(OFTControls.setLanePaused, (PEER_EID, true));
        calls[n++] = abi.encodeCall(OFTControls.setAllowlistMode, (IAllowlist.AllowlistMode.Whitelist));
        calls[n++] = abi.encodeCall(OFTControls.setBlacklisted, (_setParams(user, true)));
        calls[n++] = abi.encodeCall(OFTControls.setWhitelisted, (_setParams(attacker, true)));
        calls[n++] = abi.encodeCall(
            OFTControls.setCreditRedirectConfig, (ICreditRedirect.CreditRedirectConfig(address(oft), attacker))
        );
        calls[n++] = abi.encodeCall(OFTControls.blockPathway, (PEER_EID));
        calls[n++] = abi.encodeCall(OFTControls.clear, (Origin(PEER_EID, peer, 1), bytes32(0), ""));
        calls[n++] = abi.encodeCall(OFTControls.nilify, (PEER_EID, peer, 1, bytes32(0)));
        calls[n++] = abi.encodeCall(OFTControls.burn, (PEER_EID, peer, 1, bytes32(0)));
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.mint, (attacker, 1 ether));
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.pauseBridge, ());
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.unpauseBridge, ());
        calls[n++] = abi.encodeCall(EnumerableRoles.setRole, (attacker, 1, true));
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.setOutboundRateLimits, (_rateConfig()));
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.setInboundRateLimits, (_rateConfig()));
        calls[n++] = abi.encodeCall(EtherfiOFTUpgradeable.updateTokenSymbol, ("x", "x"));
        calls[n++] = abi.encodeWithSignature("setPeer(uint32,bytes32)", PEER_EID, bytes32(uint256(uint160(attacker))));
        calls[n++] = abi.encodeWithSignature("setMsgInspector(address)", attacker);
    }

    function test_Attacker_CannotCallAnyPrivilegedFunction() public {
        bytes[] memory calls = _privilegedCalls();
        for (uint256 i = 0; i < calls.length; i++) {
            vm.prank(attacker);
            (bool ok, ) = address(oft).call(calls[i]);
            assertFalse(ok, string.concat("attacker reached privileged call #", vm.toString(i)));
        }
    }

    function test_RoleHolders_CannotReachOtherRolesFunctions() public {
        // blacklister cannot whitelist, pause, unpause, or touch config
        vm.startPrank(blacklister);
        (bool ok, ) = address(oft).call(abi.encodeCall(OFTControls.setWhitelisted, (_setParams(user, true))));
        assertFalse(ok, "blacklister whitelisted");
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.setLanePaused, (PEER_EID, true)));
        assertFalse(ok, "blacklister paused a lane");
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.nilify, (PEER_EID, peer, 1, bytes32(0))));
        assertFalse(ok, "blacklister nilified a message");
        (ok, ) = address(oft).call(abi.encodeCall(EnumerableRoles.setRole, (blacklister, 1, true)));
        assertFalse(ok, "blacklister granted itself a role");
        vm.stopPrank();

        // message operator cannot pause, unpause, blacklist, or move lanes
        vm.startPrank(messageOperator);
        (ok, ) = address(oft).call(abi.encodeCall(EtherfiOFTUpgradeable.pauseBridge, ()));
        assertFalse(ok, "message operator paused");
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.setBlacklisted, (_setParams(user, true))));
        assertFalse(ok, "message operator blacklisted");
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.setLanePaused, (PEER_EID, true)));
        assertFalse(ok, "message operator paused a lane");
        vm.stopPrank();

        // pauser cannot unpause or touch messages
        vm.startPrank(pauser);
        (ok, ) = address(oft).call(abi.encodeCall(EtherfiOFTUpgradeable.unpauseBridge, ()));
        assertFalse(ok, "pauser unpaused");
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.nilify, (PEER_EID, peer, 1, bytes32(0))));
        assertFalse(ok, "pauser nilified a message");
        vm.stopPrank();

        // whitelister cannot blacklist
        vm.prank(whitelister);
        (ok, ) = address(oft).call(abi.encodeCall(OFTControls.setBlacklisted, (_setParams(user, true))));
        assertFalse(ok, "whitelister blacklisted");
    }

    function test_ImplementationCannotBeInitialized() public {
        EtherfiOFTUpgradeable impl = new EtherfiOFTUpgradeable(address(endpoint), makeAddr("blockedLib"));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize("x", "x", attacker);
    }

    function test_ProxyCannotBeReinitialized() public {
        vm.prank(attacker);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        oft.initialize("x", "x", attacker);
    }

    // ---------------------------------------------------------------------------------------------
    // pauses and credit redirect
    // ---------------------------------------------------------------------------------------------

    function test_GlobalPause_StopsMintButNotTransfers() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.prank(user);
        oft.transfer(user2, 1 ether);
        vm.prank(minter);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        oft.mint(user2, 1 ether);
        assertEq(oft.balanceOf(user2), 1 ether);
    }

    function test_GlobalPause_StopsInbound() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.receiveExternal(user2, 1 ether);
    }

    function test_Redirect_BlockedEscrowCannotStopInbound() public {
        _enableBlacklistMode();
        _blacklist(escrow);
        _blacklist(user2);
        _receive(user2, 5 ether);
        assertEq(oft.balanceOf(escrow), 5 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // blacklist evasion
    // ---------------------------------------------------------------------------------------------

    function test_Evasion_BlockedHolderCannotMoveBySelfOrThroughAFriend() public {
        _enableBlacklistMode();
        _blacklist(user);

        vm.prank(user);
        vm.expectRevert();
        oft.transfer(accomplice, 1 ether);

        // a blocked holder cannot pull its own tokens through an approval it gave to an accomplice
        vm.prank(user);
        oft.approve(accomplice, type(uint256).max);
        vm.prank(accomplice);
        vm.expectRevert();
        oft.transferFrom(user, accomplice, 1 ether);

        // and cannot bridge out
        vm.expectRevert();
        this.sendExternal(user, 1 ether);
        assertEq(oft.balanceOf(user), 1000 ether);
    }

    function test_Evasion_NobodyCanSendToABlockedHolder() public {
        _enableBlacklistMode();
        _blacklist(user2);
        vm.prank(user);
        vm.expectRevert();
        oft.transfer(user2, 1 ether);

        vm.prank(user);
        oft.approve(accomplice, 5 ether);
        vm.prank(accomplice);
        vm.expectRevert();
        oft.transferFrom(user, user2, 1 ether);
    }

    function test_Evasion_InboundForABlockedHolderNeverReachesIt() public {
        _enableBlacklistMode();
        _blacklist(user2);
        _receive(user2, 7 ether);
        assertEq(oft.balanceOf(user2), 0);
        assertEq(oft.balanceOf(escrow), 7 ether);
        assertEq(oft.totalSupply(), 1007 ether);
    }

    function test_Evasion_WhitelistModeBlocksEveryoneNotListed() public {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), escrow));
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();

        vm.prank(user);
        vm.expectRevert();
        oft.transfer(user2, 1 ether);
        vm.expectRevert();
        this.sendExternal(user, 1 ether);
        _receive(user2, 3 ether);
        assertEq(oft.balanceOf(escrow), 3 ether);
    }

    function test_Evasion_BlacklistAddedWhileOpenDoesNothingUntilModeFlips() public {
        _blacklist(user);
        vm.prank(user);
        oft.transfer(user2, 1 ether);
        _enableBlacklistMode();
        vm.prank(user);
        vm.expectRevert();
        oft.transfer(user2, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // supply
    // ---------------------------------------------------------------------------------------------

    /// @dev Random sends and receives, with a blocked recipient, never create or lose supply.
    function testFuzz_Supply_FollowsWhatThePeerMints(uint96[6] memory amounts, uint8[6] memory ops) public {
        _enableBlacklistMode();
        _blacklist(user2);

        uint256 expected = oft.totalSupply();
        for (uint256 i = 0; i < amounts.length; i++) {
            uint256 amount = bound(uint256(amounts[i]), 1e12, 50 ether);
            if (ops[i] % 3 == 0 && oft.balanceOf(user) >= amount) {
                OFTReceipt memory receipt = _send(user, amount, 0);
                expected -= receipt.amountReceivedLD; // the peer mints this much
            } else if (ops[i] % 3 == 1) {
                _receive(user, amount - (amount % 1e12));
                expected += amount - (amount % 1e12);
            } else {
                _receive(user2, amount - (amount % 1e12)); // redirected to escrow, still minted once
                expected += amount - (amount % 1e12);
            }
            assertEq(oft.totalSupply(), expected, "supply drifted");
        }
        assertEq(oft.balanceOf(user2), 0, "blocked holder got tokens");
    }
}
