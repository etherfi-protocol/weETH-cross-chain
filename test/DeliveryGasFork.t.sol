// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {ILayerZeroEndpointV2, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {EtherfiOFTAdapterUpgradeable} from "../contracts/EtherFiOFTAdapterUpgradeable.sol";
import {OFTControls} from "../contracts/OFTControls.sol";
import {DeliveryGas} from "../utils/DeliveryGas.sol";

/// @dev Delivers a packet with an exact gas limit, as LayerZero's executor does with the lzReceive option.
contract GasLimitedExecutor {
    function deliver(address endpoint, Origin calldata origin, address oft, bytes32 guid, bytes calldata message, uint256 gasLimit)
        external
        returns (bool ok)
    {
        (ok, ) = endpoint.call{gas: gasLimit}(
            abi.encodeCall(ILayerZeroEndpointV2.lzReceive, (origin, oft, guid, message, ""))
        );
    }
}

/**
 * @notice The smallest lzReceive gas that delivers a packet once the controls run in Blacklist mode, against the gas
 * the policy enforces for that destination (`lzReceiveGas` in registry/policy.json). A delivery on a lane that has
 * been used must need at most 80% of it. The first delivery after the upgrade, which also writes empty rate limit
 * slots, must fit in all of it.
 *
 * Run one chain at a time with --isolate, so every delivery starts with cold storage. Monad has its own gas costs:
 *   forge test --isolate --match-path test/DeliveryGasFork.t.sol --match-test 'test_Fork_base' -vv
 *   forge test --isolate --network monad --match-path test/DeliveryGasFork.t.sol --match-test test_Fork_monad -vv
 * Reads WEETH_RPC_<chain>, or the registry RPC.
 */
contract DeliveryGasForkTest is Test {
    address constant L1_WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;

    address endpoint;
    address oft;
    uint32 srcEid;
    bool adapter;
    uint256 enforcedGas;
    GasLimitedExecutor executor;

    function test_Fork_ethereum() public { _run("ethereum", 30184); }
    function test_Fork_base() public { _run("base", 30101); }
    function test_Fork_op() public { _run("op", 30101); }
    function test_Fork_bnb() public { _run("bnb", 30101); }
    function test_Fork_linea() public { _run("linea", 30101); }
    function test_Fork_unichain() public { _run("unichain", 30101); }
    function test_Fork_avax() public { _run("avax", 30101); }
    function test_Fork_hyperEVM() public { _run("hyperEVM", 30101); }
    function test_Fork_plasma() public { _run("plasma", 30101); }
    function test_Fork_ink() public { _run("ink", 30101); }
    function test_Fork_stable() public { _run("stable", 30101); }
    function test_Fork_monad() public { _run("monad", 30101); }
    function test_Fork_robinhood() public { _run("robinhood", 30101); }
    function test_Fork_arc() public { _run("arc", 30101); }

    function _run(string memory name, uint32 eid) internal {
        string memory json = vm.readFile("registry/chains.json");
        string memory p = string.concat(".", name);
        vm.createSelectFork(vm.envOr(string.concat("WEETH_RPC_", name), vm.parseJsonString(json, string.concat(p, ".RPC_URL"))));
        oft = vm.parseJsonAddress(json, string.concat(p, ".OFT"));
        endpoint = vm.parseJsonAddress(json, string.concat(p, ".L2_ENDPOINT"));
        address blockedLib = vm.parseJsonAddress(json, string.concat(p, ".BLOCKED_LIB"));
        address proxyAdmin = vm.parseJsonAddress(json, string.concat(p, ".PROXY_ADMIN"));
        adapter = keccak256(bytes(name)) == keccak256("ethereum");
        srcEid = eid;
        executor = new GasLimitedExecutor();
        enforcedGas = DeliveryGas.forDestination(uint32(vm.parseJsonUint(json, string.concat(p, ".L2_EID"))));
        emit log_named_uint(string.concat(name, ": enforced gas"), enforcedGas);

        address impl = adapter
            ? address(new EtherfiOFTAdapterUpgradeable(L1_WEETH, endpoint, blockedLib))
            : address(new EtherfiOFTUpgradeable(endpoint, blockedLib));
        bytes memory init = adapter
            ? abi.encodeCall(EtherfiOFTAdapterUpgradeable.initializeAggregateInboundLimit, (37_320 ether, 4 hours))
            : bytes("");
        vm.prank(ProxyAdmin(proxyAdmin).owner());
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(oft), impl, init);

        address blocked = makeAddr("blocked");
        address owner = OFTControls(oft).owner();
        vm.startPrank(owner);
        OFTControls(oft).setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(oft, makeAddr("escrow")));
        OFTControls(oft).setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        if (adapter) EtherfiOFTAdapterUpgradeable(oft).grantRole(keccak256("BLACKLISTER_ROLE"), owner);
        else EtherfiOFTUpgradeable(oft).setRole(owner, 4, true);
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(blocked, true);
        OFTControls(oft).setBlacklisted(params);
        vm.stopPrank();

        _measureAll(string.concat(name, ", first delivery"), blocked, enforcedGas);
        _deliverOne();
        _measureAll(string.concat(name, ", later delivery"), blocked, enforcedGas * 80 / 100);
    }

    function _measureAll(string memory label, address blocked, uint256 ceiling) internal {
        bytes memory compose = abi.encodePacked(bytes32(uint256(uint160(address(this)))), new bytes(256));
        _measure(string.concat(label, ", new recipient"), makeAddr("fresh"), "", ceiling);
        _measure(string.concat(label, ", redirect to an empty escrow"), blocked, "", ceiling);
        _measure(string.concat(label, ", new recipient, 256 byte compose"), makeAddr("fresh"), compose, ceiling);
        _measure(string.concat(label, ", redirect, 256 byte compose"), blocked, compose, ceiling);
    }

    /// @dev Writes the lane and aggregate rate limit slots, then waits a day.
    function _deliverOne() internal {
        (Origin memory origin, bytes memory message) = _verify(makeAddr("earlier"), "");
        assertTrue(executor.deliver(endpoint, origin, oft, bytes32("guid"), message, 1_000_000), "earlier delivery");
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _verify(address to, bytes memory compose) internal returns (Origin memory origin, bytes memory message) {
        bytes32 peer = OFTControls(oft).peers(srcEid);
        origin = Origin(srcEid, peer, ILayerZeroEndpointV2(endpoint).inboundNonce(oft, srcEid, peer) + 1);
        message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(1e6), compose);
        (address lib, ) = ILayerZeroEndpointV2(endpoint).getReceiveLibrary(oft, srcEid);
        vm.prank(lib);
        ILayerZeroEndpointV2(endpoint).verify(origin, oft, keccak256(abi.encodePacked(bytes32("guid"), message)));
    }

    function _measure(string memory label, address to, bytes memory compose, uint256 ceiling) internal {
        // undone at the end: an earlier undelivered packet would add its own nonce check to the next delivery
        uint256 id = vm.snapshotState();
        (Origin memory origin, bytes memory message) = _verify(to, compose);

        uint256 low = 30_000;
        uint256 high = 1_000_000;
        while (high - low > 100) {
            uint256 mid = (low + high) / 2;
            if (_delivers(origin, message, mid)) high = mid;
            else low = mid;
        }
        emit log_named_uint(string.concat(label, ": gas needed"), high);
        assertTrue(_delivers(origin, message, high), "delivery failed");
        vm.revertToState(id);
        assertLe(high, ceiling, string.concat(label, ": raise lzReceiveGas in registry/policy.json"));
    }

    function _delivers(Origin memory origin, bytes memory message, uint256 gasLimit) internal returns (bool ok) {
        uint256 id = vm.snapshotState();
        ok = executor.deliver(endpoint, origin, oft, bytes32("guid"), message, gasLimit);
        vm.revertToState(id);
    }
}
