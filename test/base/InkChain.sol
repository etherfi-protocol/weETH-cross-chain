// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {EtherfiOFTUpgradeable} from "../../contracts/EtherfiOFTUpgradeable.sol";
import {PairwiseRateLimiter} from "../../contracts/PairwiseRateLimiter.sol";
import {EtherFiTimelock} from "../../contracts/EtherFiTimelock.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {OFTEndpointMock} from "../mock/OFTEndpointMock.sol";
import {DeliveryGas} from "../../utils/DeliveryGas.sol";

struct EnforcedOptionParam {
    uint32 eid;
    uint16 msgType;
    bytes options;
}

interface ISetEnforcedOptions {
    function setEnforcedOptions(EnforcedOptionParam[] calldata params) external;
}

/// @dev Answers getThreshold() like the Safes the scripts look for.
contract SafeMock {
    function getThreshold() external pure returns (uint256) {
        return 4;
    }
}

/**
 * @dev A local copy of the Ink deployment at its registry addresses: proxy, ProxyAdmin, timelock, Safe and endpoint
 * mock, with lanes to Ethereum and Base. Lets the oft-controls scripts run without an RPC.
 */
abstract contract InkChain is Test {
    uint32 constant ETH_EID = 30101;
    uint32 constant BASE_EID = 30184;
    uint256 constant LIMIT = 1000 ether;
    uint256 constant WINDOW = 4 hours;

    address constant PAUSER_EOA = 0x9AF1298993DC1f397973C62A5D47a284CF76844D;
    address constant SAFE = 0x7a00657a45420044bc526B90Ad667aFfaee0A868;

    EtherfiOFTUpgradeable oft;
    OFTEndpointMock endpoint;
    address timelock;
    address blockedLib;

    function _deployInk(address implementation) internal {
        string memory json = vm.readFile("registry/chains.json");
        oft = EtherfiOFTUpgradeable(vm.parseJsonAddress(json, ".ink.OFT"));
        endpoint = OFTEndpointMock(vm.parseJsonAddress(json, ".ink.L2_ENDPOINT"));
        timelock = vm.parseJsonAddress(json, ".ink.TIMELOCK");
        blockedLib = vm.parseJsonAddress(json, ".ink.BLOCKED_LIB");

        vm.warp(1_800_000_000);
        vm.etch(SAFE, type(SafeMock).runtimeCode);
        deployCodeTo("OFTEndpointMock.sol:OFTEndpointMock", abi.encode(uint32(30339)), address(endpoint));
        endpoint.setBlockedLibrary(blockedLib);
        address[] memory safe = new address[](1);
        safe[0] = SAFE;
        deployCodeTo(
            "EtherFiTimelock.sol:EtherFiTimelock", abi.encode(uint256(3 days), safe, safe, address(0)), timelock
        );

        if (implementation == address(0)) implementation = address(new EtherfiOFTUpgradeable(address(endpoint), blockedLib));
        bytes memory init = abi.encodeCall(EtherfiOFTUpgradeable.initialize, ("Wrapped eETH", "weETH", timelock));
        // the registry ProxyAdmin is the first contract the proxy creates
        vm.setNonce(address(oft), 1);
        deployCodeTo(
            "TransparentUpgradeableProxy.sol:TransparentUpgradeableProxy",
            abi.encode(implementation, timelock, init),
            address(oft)
        );
        assertEq(
            address(uint160(uint256(vm.load(address(oft), ERC1967Utils.ADMIN_SLOT)))),
            vm.parseJsonAddress(json, ".ink.PROXY_ADMIN"),
            "ProxyAdmin is not at its registry address"
        );

        vm.startPrank(timelock);
        oft.setRole(PAUSER_EOA, 2, true);
        oft.setRole(SAFE, 3, true);
        _openLane(ETH_EID, vm.parseJsonAddress(json, ".ethereum.OFT"));
        _openLane(BASE_EID, vm.parseJsonAddress(json, ".base.OFT"));
        vm.stopPrank();
    }

    function _openLane(uint32 eid, address peer) internal {
        oft.setPeer(eid, bytes32(uint256(uint160(peer))));
        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](1);
        limits[0] = PairwiseRateLimiter.RateLimitConfig(eid, LIMIT, WINDOW);
        oft.setInboundRateLimits(limits);
        oft.setOutboundRateLimits(limits);
        _setEnforcedGas(eid, 170_000);
    }

    function _setEnforcedGas(uint32 eid, uint128 gasLimit) internal {
        EnforcedOptionParam[] memory options = new EnforcedOptionParam[](2);
        options[0] = EnforcedOptionParam(eid, 1, DeliveryGas.encode(gasLimit));
        options[1] = EnforcedOptionParam(eid, 2, DeliveryGas.encode(gasLimit));
        ISetEnforcedOptions(address(oft)).setEnforcedOptions(options);
    }

    /// @dev Runs a script's Safe file: its one call, from its Safe.
    function _sendSafeFile(string memory file) internal {
        string memory json = vm.readFile(file);
        _sendFrom(vm.parseJsonAddress(json, ".safeAddress"), json, ".transactions[0]");
    }

    function _sendFrom(address from, string memory json, string memory at) internal {
        address to = vm.parseJsonAddress(json, string.concat(at, ".to"));
        bytes memory data = vm.parseJsonBytes(json, string.concat(at, ".data"));
        vm.prank(from);
        (bool ok, bytes memory ret) = to.call(data);
        assertTrue(ok, string.concat("file call reverted: ", vm.toString(ret)));
    }
}
