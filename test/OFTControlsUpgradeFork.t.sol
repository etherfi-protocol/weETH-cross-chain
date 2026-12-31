// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {ILayerZeroEndpointV2, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {IOFT, SendParam, OFTReceipt, MessagingFee, MessagingReceipt} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";

import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {EtherfiOFTAdapterUpgradeable} from "../contracts/EtherFiOFTAdapterUpgradeable.sol";
import {OFTControls} from "../contracts/OFTControls.sol";
import {PairwiseRateLimiter} from "../contracts/PairwiseRateLimiter.sol";
import {UpgradeBatch} from "../scripts/oft-controls/UpgradeBatch.s.sol";
import {DeployImpl} from "../scripts/oft-controls/DeployImpl.s.sol";
import {CutOffChain} from "../scripts/oft-controls/CutOffChain.s.sol";
import {CheckUpgrade} from "../scripts/oft-controls/CheckUpgrade.s.sol";

interface IOFTCommon {
    function owner() external view returns (address);
    function peers(uint32 eid) external view returns (bytes32);
}

interface IEndpointDelegates {
    function delegates(address oapp) external view returns (address);
}

interface ITimelockDelay {
    function getMinDelay() external view returns (uint256);
}

/// @dev The builder on a policy text the test passes in.
contract UpgradeBatchWithPolicy is UpgradeBatch {
    string internal policyText;

    constructor(string memory _policy) {
        policyText = _policy;
    }

    function _readPolicy() internal view override returns (string memory) {
        return policyText;
    }
}

/**
 * @notice Upgrades the live weETH proxies on a fork through the real authority path and checks the result:
 * 1. UpgradeBatch.s.sol builds the Safe bundles from live state. The proposer Safe schedules each batch on the
 *    real timelock, an early execute reverts, the test waits out the real delay and the executor runs it.
 * 2. Every pre-upgrade read is unchanged, the allowlist runs in the policy mode with an empty list, and
 *    quoteSend, send and receive still work through the real endpoint. CheckUpgrade.s.sol passes on the result
 *    and fails once a role differs from the policy.
 * 3. The controls work with the role holders the batch granted, and the message operator calls act on packets
 *    verified on the live endpoint by the live receive library.
 * 4. The UNPAUSER can revoke a pauser and block a pathway with the chain's BlockedMessageLib; only the LayerZero
 *    delegate (the owner timelock) can restore the libraries.
 *
 * Reads the RPC from registry/chains.json, or from WEETH_RPC_<chain> when set. WEETH_FORK_BLOCK_<chain> pins
 * the block. The bundles go to cache/oft-controls-fork, not to the output folder. The builder also reads the
 * other side of every lane; name a chain without a working RPC in OFT_CONTROLS_UNCHECKED_LANES. Run one chain at a
 * time:
 *   forge test --match-path test/OFTControlsUpgradeFork.t.sol --match-test test_Fork_base --threads 1
 */
contract OFTControlsUpgradeForkTest is Test {
    address constant L1_WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    uint32 constant ETH_EID = 30101;
    uint32 constant BASE_EID = 30184;
    bytes32 constant REVERTED = keccak256("revert");
    bytes32 constant NIL_PAYLOAD_HASH = bytes32(type(uint256).max);

    mapping(uint32 eid => bool) internal registryEid;

    struct Target {
        string name;
        address oft;
        address endpoint;
        address blockedLib;
        bool adapter;
        uint32 peerEid;
    }

    string constant OUT = "cache/oft-controls-fork";

    string policy;
    address user = makeAddr("user");
    address user2 = makeAddr("user2");

    // ---------------------------------------------------------------------------------------------
    // one test per live chain
    // ---------------------------------------------------------------------------------------------

    function test_Fork_ethereum() public { _run("ethereum"); }
    function test_Fork_base() public { _run("base"); }
    function test_Fork_op() public { _run("op"); }
    function test_Fork_bnb() public { _run("bnb"); }
    function test_Fork_linea() public { _run("linea"); }
    function test_Fork_unichain() public { _run("unichain"); }
    function test_Fork_avax() public { _run("avax"); }
    function test_Fork_hyperEVM() public { _run("hyperEVM"); }
    function test_Fork_plasma() public { _run("plasma"); }
    function test_Fork_ink() public { _run("ink"); }
    function test_Fork_stable() public { _run("stable"); }
    function test_Fork_monad() public { _run("monad"); }
    function test_Fork_robinhood() public { _run("robinhood"); }
    function test_Fork_arc() public { _run("arc"); }

    // ---------------------------------------------------------------------------------------------
    // flow
    // ---------------------------------------------------------------------------------------------

    function _run(string memory name) internal {
        Target memory c = _load(name);
        _fork(name);
        policy = vm.readFile("registry/oft-controls.json");
        assertTrue(IOFTCommon(c.oft).peers(c.peerEid) != bytes32(0), "no peer for test lane");

        (address[] memory pausersBefore, address[] memory unpausersBefore) = _l2RoleHolders(c);
        address newImpl = _deployImpl(c);
        vm.setEnv("OFT_CONTROLS_OUT", OUT);
        _closeUnregisteredLanes(c, newImpl);
        if (c.adapter) _lowAggregateCapStopsTheBuild(c, newImpl);
        new UpgradeBatch().build(name, newImpl);
        string memory bundle = string.concat(OUT, "/", name);
        // Ethereum raises its enforced gas in a batch of its own, which can run before the upgrade
        string memory options = string.concat(bundle, "-options");
        if (vm.exists(string.concat(options, "-schedule.json"))) _scheduleWaitExecute(options);

        // rate limits refill with time, so read both sides at the moment the upgrade executes
        uint256 scheduledAt = vm.getBlockTimestamp();
        vm.warp(scheduledAt + ITimelockDelay(IOFTCommon(_proxyAdmin(c)).owner()).getMinDelay());
        bytes32[] memory before = _snapshot(c);
        uint256 feeBefore = _quoteFee(c);
        vm.warp(scheduledAt);
        _scheduleWaitExecute(string.concat(bundle, "-upgrade"));

        bytes32[] memory afterUpgrade = _snapshot(c);
        assertGe(_quoteFee(c), feeBefore, "send fee after the enforced gas went up");
        for (uint256 i = 0; i < before.length; i++) {
            assertEq(afterUpgrade[i], before[i], string.concat(name, ": read changed after upgrade, index ", vm.toString(i)));
        }
        // the batch may add policy holders; every holder from before keeps its role
        for (uint256 i = 0; i < pausersBefore.length; i++) {
            assertTrue(EtherfiOFTUpgradeable(c.oft).hasRole(pausersBefore[i], 2), "pauser lost its role");
        }
        for (uint256 i = 0; i < unpausersBefore.length; i++) {
            assertTrue(EtherfiOFTUpgradeable(c.oft).hasRole(unpausersBefore[i], 3), "unpauser lost its role");
        }
        assertEq(address(uint160(uint256(vm.load(c.oft, ERC1967Utils.IMPLEMENTATION_SLOT)))), newImpl);

        // right after the upgrade step, before any other batch: every live inbound lane still delivers
        _everyLiveLaneReceives(c);
        _unconfiguredLaneReverts(c);
        string memory roles = string.concat(bundle, "-roles");
        if (vm.exists(string.concat(roles, "-schedule.json"))) _scheduleWaitExecute(roles);

        _checkUpgradeScript(c);
        _controlsMatchPolicy(c);
        _rolesFromBatch(c);
        _existingFlowsStillWork(c);
        _globalPauseWorks(c);
        _lanePauseWorks(c);
        _cutOffScriptWorks(c);
        _blacklistWorks(c);
        // before the aggregate check, which leaves no inbound room on Ethereum
        _revokePauserWorks(c);
        _blockPathwayWorks(c);
        if (c.adapter) _aggregateCapWorks(c);
        _messageOperatorWorksOnVerifiedPackets(c);
    }

    /// @dev Solady role holders on an L2 token. Legacy OZ AccessControl chains and the adapter have none to list.
    function _l2RoleHolders(Target memory c) internal returns (address[] memory pausers, address[] memory unpausers) {
        if (c.adapter) return (pausers, unpausers);
        (bool ok, bytes memory ret) = c.oft.staticcall(abi.encodeWithSignature("roleHolders(uint256)", 2));
        if (!ok) return (pausers, unpausers);
        pausers = abi.decode(ret, (address[]));
        unpausers = EtherfiOFTUpgradeable(c.oft).roleHolders(3);
        emit log_named_uint(string.concat(c.name, ": PAUSER holders before upgrade"), pausers.length);
        if (pausers.length == 1) emit log_named_address("  sole pauser before upgrade", pausers[0]);
    }

    function _load(string memory name) internal view returns (Target memory c) {
        string memory json = vm.readFile("registry/chains.json");
        string memory p = string.concat(".", name);
        c.name = name;
        c.oft = vm.parseJsonAddress(json, string.concat(p, ".OFT"));
        c.endpoint = vm.parseJsonAddress(json, string.concat(p, ".L2_ENDPOINT"));
        c.blockedLib = vm.parseJsonAddress(json, string.concat(p, ".BLOCKED_LIB"));
        c.adapter = keccak256(bytes(name)) == keccak256("ethereum");
        // the lane we exercise: L2s talk to Ethereum, the L1 adapter talks to Base
        c.peerEid = c.adapter ? BASE_EID : ETH_EID;
    }

    function _fork(string memory name) internal {
        string memory registryRpc =
            vm.parseJsonString(vm.readFile("registry/chains.json"), string.concat(".", name, ".RPC_URL"));
        string memory rpc = vm.envOr(string.concat("WEETH_RPC_", name), registryRpc);
        uint256 blockNumber = vm.envOr(string.concat("WEETH_FORK_BLOCK_", name), uint256(0));
        if (blockNumber == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, blockNumber);
    }

    // ---------------------------------------------------------------------------------------------
    // 1. the upgrade, through the real Safe and timelock path
    // ---------------------------------------------------------------------------------------------

    /// @dev Deploys through the live CreateX factory. A second run keeps the deployed code, and other code at the
    /// same address stops the script.
    function _deployImpl(Target memory c) internal returns (address impl) {
        DeployImpl script = new DeployImpl();
        impl = script.deploy(c.name);
        assertGt(impl.code.length, 0, "no implementation");
        assertEq(script.deploy(c.name), impl, "second run moved the address");

        bytes memory code = impl.code;
        vm.etch(impl, abi.encodePacked(code, hex"00"));
        vm.expectRevert("implementation code differs from the local build");
        script.deploy(c.name);
        vm.etch(impl, code);
    }

    function _lowAggregateCapStopsTheBuild(Target memory c, address newImpl) internal {
        string memory low = vm.replace(
            policy, '"aggregateInboundLimit": "37320000000000000000000"', '"aggregateInboundLimit": "9999000000000000000000"'
        );
        UpgradeBatch builder = new UpgradeBatchWithPolicy(low);
        vm.expectRevert("aggregate inbound cap is below the largest inbound lane limit");
        builder.build(c.name, newImpl);
    }

    /// @dev The builder refuses a live peer that the registry does not list, and names it. The test closes each such
    /// lane as the owner and goes on.
    function _closeUnregisteredLanes(Target memory c, address newImpl) internal {
        string memory json = vm.readFile("registry/chains.json");
        string[] memory names = vm.parseJsonKeys(json, "$");
        for (uint256 i = 0; i < names.length; i++) {
            registryEid[uint32(vm.parseJsonUint(json, string.concat(".", names[i], ".L2_EID")))] = true;
        }
        for (uint32 eid = 30101; eid <= 30450; eid++) {
            if (registryEid[eid] || IOFTCommon(c.oft).peers(eid) == bytes32(0)) continue;
            UpgradeBatch builder = new UpgradeBatch();
            try builder.build(c.name, newImpl) {
                revert("the builder accepted a peer outside the registry");
            } catch Error(string memory reason) {
                assertTrue(vm.contains(reason, "live peers that registry/chains.json does not list"), reason);
                assertTrue(vm.contains(reason, vm.toString(eid)), reason);
            }
            vm.prank(_owner(c));
            EtherfiOFTUpgradeable(c.oft).setPeer(eid, bytes32(0));
        }
    }

    function _proxyAdmin(Target memory c) internal view returns (address) {
        return address(uint160(uint256(vm.load(c.oft, ERC1967Utils.ADMIN_SLOT))));
    }

    /// @dev The post-upgrade check passes on the real result and fails when one role holder is not in the policy.
    function _checkUpgradeScript(Target memory c) internal {
        CheckUpgrade script = new CheckUpgrade();
        script.check(c.name);

        uint256 id = vm.snapshotState();
        vm.prank(_owner(c));
        if (c.adapter) EtherfiOFTAdapterUpgradeable(c.oft).revokeRole(keccak256("BLACKLISTER_ROLE"), _policyAddress(c, "blacklister"));
        else EtherfiOFTUpgradeable(c.oft).setRole(user, 2, true);
        vm.expectRevert(bytes(string.concat(c.name, ": the upgrade does not match the registry, see FAIL rows")));
        script.check(c.name);
        vm.revertToState(id);
    }

    /// @dev Delivers a small amount from every registry chain the contract peers with and accepts inbound from.
    /// Lanes whose live inbound limit is 0 (exit-only routes) are closed before the upgrade too, so they are skipped.
    function _everyLiveLaneReceives(Target memory c) internal {
        string memory chains = vm.readFile("registry/chains.json");
        string[] memory names = vm.parseJsonKeys(chains, "$");
        uint256 lanes;
        for (uint256 i = 0; i < names.length; i++) {
            uint32 eid = uint32(vm.parseJsonUint(chains, string.concat(".", names[i], ".L2_EID")));
            if (IOFTCommon(c.oft).peers(eid) == bytes32(0)) continue;
            (,, uint256 limit, ) = EtherfiOFTUpgradeable(c.oft).inboundRateLimits(eid);
            if (limit == 0) continue;
            uint256 amount = limit < 0.01 ether ? limit - (limit % 1e12) : 0.01 ether;
            uint256 before = _balance(c, user2);
            (bool ok, bytes memory err) = _receiveFrom(c, eid, user2, amount);
            assertTrue(ok, string.concat(c.name, ": inbound from ", names[i], " failed after the upgrade: ", vm.toString(err)));
            assertEq(_balance(c, user2) - before, amount, "inbound amount");
            lanes++;
        }
        assertGt(lanes, 0, "no live inbound lane");
        emit log_named_uint(string.concat(c.name, ": live inbound lanes that deliver right after the upgrade"), lanes);
    }

    /// @dev A lane with a peer but no inbound limit fails closed.
    function _unconfiguredLaneReverts(Target memory c) internal {
        uint32 eid = 30999;
        (,, uint256 limit, ) = EtherfiOFTUpgradeable(c.oft).inboundRateLimits(eid);
        assertEq(limit, 0, "test eid already has a limit");
        vm.prank(_owner(c));
        EtherfiOFTUpgradeable(c.oft).setPeer(eid, bytes32(uint256(uint160(makeAddr("unconfiguredPeer")))));
        (bool ok, bytes memory err) = _receiveFrom(c, eid, user2, 1 ether);
        assertFalse(ok, "unconfigured lane delivered");
        assertEq(bytes4(err), PairwiseRateLimiter.InboundRateLimitExceeded.selector, "unconfigured lane revert");
        vm.prank(_owner(c));
        EtherfiOFTUpgradeable(c.oft).setPeer(eid, bytes32(0));
    }

    /// @dev Replays one Safe bundle pair: schedule from the proposer Safe, early execute reverts, wait, execute.
    function _scheduleWaitExecute(string memory base) internal {
        (address proposer, address timelock, bytes memory schedule) = _bundle(string.concat(base, "-schedule.json"));
        (address executor, address timelock2, bytes memory execute) = _bundle(string.concat(base, "-execute.json"));
        assertEq(timelock, timelock2, "schedule and execute target different timelocks");
        uint256 delay = ITimelockDelay(timelock).getMinDelay();
        assertGt(delay, 0, "timelock has no delay");

        vm.prank(proposer);
        (bool ok, bytes memory ret) = timelock.call(schedule);
        assertTrue(ok, string.concat("schedule failed: ", vm.toString(ret)));

        uint256 scheduledAt = vm.getBlockTimestamp();
        vm.warp(scheduledAt + delay - 1);
        vm.prank(executor);
        (ok, ) = timelock.call(execute);
        assertFalse(ok, "execute before the delay should revert");

        vm.warp(scheduledAt + delay);
        vm.prank(executor);
        (ok, ret) = timelock.call(execute);
        assertTrue(ok, string.concat("execute failed: ", vm.toString(ret)));
        emit log_named_uint(string.concat(base, ": executed after delay (s)"), delay);
    }

    function _bundle(string memory file) internal view returns (address safe, address to, bytes memory data) {
        string memory json = vm.readFile(file);
        safe = vm.parseJsonAddress(json, ".safeAddress");
        to = vm.parseJsonAddress(json, ".transactions[0].to");
        data = vm.parseJsonBytes(json, ".transactions[0].data");
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"), "bundle should hold one timelock call");
    }

    // ---------------------------------------------------------------------------------------------
    // 2. nothing that existed before changes
    // ---------------------------------------------------------------------------------------------

    function _sendParam(uint32 dstEid, uint256 amount) internal pure returns (SendParam memory) {
        return SendParam(dstEid, bytes32(uint256(uint160(address(0xBEEF)))), amount, 0, "", "", "");
    }

    /// @dev Hash of the return data of each read, or of the revert, so a missing function matches itself.
    function _snapshot(Target memory c) internal view returns (bytes32[] memory out) {
        uint32 peerEid = c.peerEid;
        bytes[] memory calls = new bytes[](17);
        uint256 n;
        calls[n++] = abi.encodeWithSignature("owner()");
        calls[n++] = abi.encodeWithSignature("paused()");
        calls[n++] = abi.encodeWithSignature("decimalConversionRate()");
        calls[n++] = abi.encodeWithSignature("sharedDecimals()");
        calls[n++] = abi.encodeWithSignature("msgInspector()");
        calls[n++] = abi.encodeWithSignature("token()");
        calls[n++] = abi.encodeWithSignature("name()");
        calls[n++] = abi.encodeWithSignature("symbol()");
        calls[n++] = abi.encodeWithSignature("decimals()");
        calls[n++] = abi.encodeWithSignature("totalSupply()");
        calls[n++] = abi.encodeWithSignature("peers(uint32)", peerEid);
        calls[n++] = abi.encodeWithSignature("peers(uint32)", ETH_EID);
        calls[n++] = abi.encodeWithSignature("outboundRateLimits(uint32)", peerEid);
        calls[n++] = abi.encodeWithSignature("inboundRateLimits(uint32)", peerEid);
        calls[n++] = abi.encodeWithSignature("getAmountCanBeSent(uint32)", peerEid);
        calls[n++] = abi.encodeWithSignature("getAmountCanBeReceived(uint32)", peerEid);
        calls[n++] = abi.encodeWithSignature("quoteOFT((uint32,bytes32,uint256,uint256,bytes,bytes,bytes))", _sendParam(peerEid, 1 ether));

        out = new bytes32[](n + 3);
        for (uint256 i = 0; i < n; i++) {
            (bool ok, bytes memory ret) = c.oft.staticcall(calls[i]);
            out[i] = ok ? keccak256(ret) : REVERTED;
        }
        (bool delegateOk, bytes memory delegate) = c.endpoint.staticcall(abi.encodeWithSignature("delegates(address)", c.oft));
        out[n] = delegateOk ? keccak256(delegate) : REVERTED;
        out[n + 1] = vm.load(c.oft, ERC1967Utils.ADMIN_SLOT);
        // rate limit mappings live in slots 0 and 1 and must not move
        out[n + 2] = keccak256(abi.encode(vm.load(c.oft, bytes32(uint256(keccak256(abi.encode(peerEid, uint256(0)))) + 2)), vm.load(c.oft, bytes32(uint256(keccak256(abi.encode(peerEid, uint256(1)))) + 2))));
    }

    /// @dev quoteSend is not part of the snapshot: raising the enforced gas raises its fee.
    function _quoteFee(Target memory c) internal view returns (uint256) {
        return EtherfiOFTUpgradeable(c.oft).quoteSend(_sendParam(c.peerEid, 1 ether), false).nativeFee;
    }

    function _controlsMatchPolicy(Target memory c) internal view {
        OFTControls oft = OFTControls(c.oft);
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Blacklist), "allowlist mode");
        assertEq(oft.blacklistedCount(), 0, "blacklist starts empty");
        ICreditRedirect.CreditRedirectConfig memory config = oft.creditRedirectConfig();
        assertEq(config.allowlist, c.oft, "redirect allowlist");
        assertEq(config.escrow, _escrow(c), "redirect escrow");
        assertFalse(oft.isLanePaused(c.peerEid), "lane paused");
        assertFalse(PausableUpgradeable(c.oft).paused(), "paused");
    }

    /// @dev The batch handed out the policy's roles and carried the sync-pool minters over.
    function _rolesFromBatch(Target memory c) internal {
        address pauser = _policyAddress(c, "pauser");
        address unpauser = _policyAddress(c, "unpauser");
        if (c.adapter) {
            EtherfiOFTAdapterUpgradeable a = EtherfiOFTAdapterUpgradeable(c.oft);
            assertTrue(a.hasRole(a.PAUSER_ROLE(), pauser), "pauser");
            assertTrue(a.hasRole(a.UNPAUSER_ROLE(), unpauser), "unpauser");
            assertTrue(a.hasRole(a.BLACKLISTER_ROLE(), _policyAddress(c, "blacklister")), "blacklister");
            return;
        }
        EtherfiOFTUpgradeable t = EtherfiOFTUpgradeable(c.oft);
        assertTrue(t.hasRole(pauser, 2), "pauser");
        assertTrue(t.hasRole(unpauser, 3), "unpauser");
        assertTrue(t.hasRole(_policyAddress(c, "blacklister"), 4), "blacklister");
        address[] memory minters = vm.parseJsonAddressArray(policy, string.concat(".chains.", c.name, ".minters"));
        for (uint256 i = 0; i < minters.length; i++) assertTrue(t.hasRole(minters[i], 1), "minter carried over");
        address[] memory pausers = t.roleHolders(2);
        emit log_named_uint(string.concat(c.name, ": PAUSER holders after upgrade"), pausers.length);
        if (pausers.length == 1) emit log_named_address("  sole pauser", pausers[0]);
    }

    function _policyKey(Target memory c, string memory field) internal view returns (string memory) {
        string memory own = string.concat(".chains.", c.name, ".", field);
        return vm.keyExistsJson(policy, own) ? own : string.concat(".defaults.", field);
    }

    /// @dev The first policy holder of the role. For PAUSER that is the EOA, the Safe is second.
    function _policyAddress(Target memory c, string memory role) internal view returns (address) {
        return vm.parseJsonAddressArray(policy, _policyKey(c, role))[0];
    }

    function _escrow(Target memory c) internal view returns (address) {
        return vm.parseJsonAddress(policy, _policyKey(c, "escrow"));
    }

    function _owner(Target memory c) internal view returns (address) {
        return IOFTCommon(c.oft).owner();
    }

    function _fund(Target memory c, address to, uint256 amount) internal {
        if (c.adapter) {
            // the lockbox holds the L1 weETH, borrow from it
            vm.prank(c.oft);
            IERC20(L1_WEETH).transfer(to, amount);
        } else {
            vm.prank(_minter(c));
            EtherfiOFTUpgradeable(c.oft).mint(to, amount);
        }
    }

    /// @dev The chain's sync-pool minter when it has one, otherwise a test minter granted by the owner.
    function _minter(Target memory c) internal returns (address minter) {
        address[] memory minters = vm.parseJsonAddressArray(policy, string.concat(".chains.", c.name, ".minters"));
        if (minters.length != 0) return minters[0];
        minter = makeAddr("testMinter");
        if (!EtherfiOFTUpgradeable(c.oft).hasRole(minter, 1)) {
            vm.prank(_owner(c));
            EtherfiOFTUpgradeable(c.oft).setRole(minter, 1, true);
        }
    }

    function _balance(Target memory c, address who) internal view returns (uint256) {
        return IERC20(c.adapter ? L1_WEETH : c.oft).balanceOf(who);
    }

    function _send(Target memory c, address from, uint256 amount) internal returns (bool ok, OFTReceipt memory receipt) {
        return _sendTo(c, c.peerEid, from, amount);
    }

    function _sendTo(Target memory c, uint32 dstEid, address from, uint256 amount)
        internal
        returns (bool ok, OFTReceipt memory receipt)
    {
        SendParam memory param = SendParam(dstEid, bytes32(uint256(uint160(from))), amount, 0, "", "", "");
        MessagingFee memory fee = EtherfiOFTUpgradeable(c.oft).quoteSend(param, false);
        assertGt(fee.nativeFee, 0, "quoteSend returned no fee");
        vm.deal(from, fee.nativeFee + 1 ether);
        if (c.adapter) {
            vm.prank(from);
            IERC20(L1_WEETH).approve(c.oft, amount);
        }
        vm.prank(from);
        bytes memory ret;
        (ok, ret) = c.oft.call{value: fee.nativeFee}(abi.encodeCall(IOFT.send, (param, fee, from)));
        if (ok) (, receipt) = abi.decode(ret, (MessagingReceipt, OFTReceipt));
    }

    function _receive(Target memory c, address to, uint256 amountLD) internal returns (bool ok) {
        (ok, ) = _receiveFrom(c, c.peerEid, to, amountLD);
    }

    function _receiveFrom(Target memory c, uint32 srcEid, address to, uint256 amountLD)
        internal
        returns (bool ok, bytes memory err)
    {
        Origin memory origin = Origin(srcEid, IOFTCommon(c.oft).peers(srcEid), 1);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amountLD / 1e12));
        vm.prank(c.endpoint);
        (ok, err) = c.oft.call(
            abi.encodeWithSignature(
                "lzReceive((uint32,bytes32,uint64),bytes32,bytes,address,bytes)",
                origin,
                keccak256("guid"),
                message,
                address(0),
                ""
            )
        );
    }

    function _existingFlowsStillWork(Target memory c) internal {
        _fund(c, user, 10 ether);
        uint256 userBefore = _balance(c, user);
        (bool ok, OFTReceipt memory receipt) = _send(c, user, 1 ether);
        assertTrue(ok, "send through the real endpoint");
        assertEq(receipt.amountSentLD, 1 ether, "sent");
        assertEq(receipt.amountReceivedLD, 1 ether, "received");
        assertEq(_balance(c, user), userBefore - 1 ether, "sender balance");

        uint256 user2Before = _balance(c, user2);
        assertTrue(_receive(c, user2, 2 ether), "receive");
        assertEq(_balance(c, user2), user2Before + 2 ether, "recipient balance");
    }

    // ---------------------------------------------------------------------------------------------
    // 3. the controls, used by the holders the batch granted
    // ---------------------------------------------------------------------------------------------

    function _globalPauseWorks(Target memory c) internal {
        address pauser = _policyAddress(c, "pauser");
        address unpauser = _policyAddress(c, "unpauser");
        vm.prank(pauser);
        EtherfiOFTUpgradeable(c.oft).pauseBridge();
        (bool ok, ) = _send(c, user, 0.1 ether);
        assertFalse(ok, "send while paused");
        assertFalse(_receive(c, user2, 0.1 ether), "receive while paused");

        if (!c.adapter) {
            address minter = _minter(c);
            vm.prank(minter);
            vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
            EtherfiOFTUpgradeable(c.oft).mint(user, 1 ether);
        }

        // the pauser cannot lift its own pause
        vm.prank(pauser);
        (ok, ) = c.oft.call(abi.encodeCall(EtherfiOFTUpgradeable.unpauseBridge, ()));
        assertFalse(ok, "pauser unpaused");

        vm.prank(unpauser);
        EtherfiOFTUpgradeable(c.oft).unpauseBridge();
        (ok, ) = _send(c, user, 0.1 ether);
        assertTrue(ok, "send after unpause");
    }

    function _lanePauseWorks(Target memory c) internal {
        OFTControls oft = OFTControls(c.oft);
        vm.prank(_policyAddress(c, "pauser"));
        oft.setLanePaused(c.peerEid, true);
        (bool ok, ) = _send(c, user, 0.1 ether);
        assertFalse(ok, "send on a paused lane");
        assertFalse(_receive(c, user2, 0.1 ether), "receive on a paused lane");
        vm.prank(_policyAddress(c, "unpauser"));
        oft.setLanePaused(c.peerEid, false);
        (ok, ) = _send(c, user, 0.1 ether);
        assertTrue(ok, "send after lane unpause");
    }

    /// @dev CutOffChain simulates its steps on this fork. Its own checks pass and the lane ends paused and blocked.
    function _cutOffScriptWorks(Target memory c) internal {
        uint256 id = vm.snapshotState();
        vm.setEnv("CUT_OFF_OUT", "cache/cut-off-fork");
        new CutOffChain().cutOff(c.name, c.peerEid);
        assertTrue(OFTControls(c.oft).isLanePaused(c.peerEid), "lane paused by the cut-off script");
        assertEq(ILayerZeroEndpointV2(c.endpoint).getSendLibrary(c.oft, c.peerEid), c.blockedLib, "lane blocked");
        vm.revertToState(id);
    }

    /// @dev A blocked recipient's credit goes to the escrow and a blocked holder cannot bridge out.
    function _blacklistWorks(Target memory c) internal {
        OFTControls oft = OFTControls(c.oft);
        _fund(c, user2, 3 ether);
        address escrow = _escrow(c);
        IAllowlist.SetAllowlistParam[] memory params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user2, true);
        vm.prank(_policyAddress(c, "blacklister"));
        oft.setBlacklisted(params);

        uint256 escrowBefore = _balance(c, escrow);
        uint256 user2Before = _balance(c, user2);
        assertTrue(_receive(c, user2, 1 ether), "receive for a blocked recipient still executes");
        assertEq(_balance(c, escrow) - escrowBefore, 1 ether, "redirected to escrow");
        assertEq(_balance(c, user2), user2Before, "blocked recipient got nothing");
        (bool ok, ) = _send(c, user2, 0.1 ether);
        assertFalse(ok, "blocked holder bridged out");

        vm.prank(_owner(c));
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Open);
        (ok, ) = _send(c, user2, 0.1 ether);
        assertTrue(ok, "same holder bridges once the mode is Open");

        params[0].isEnabled = false;
        vm.prank(_policyAddress(c, "blacklister"));
        oft.setBlacklisted(params);
        vm.prank(_owner(c));
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
    }

    /// @dev The cap the batch set binds nothing today; once the owner lowers it, it limits every lane together.
    function _aggregateCapWorks(Target memory c) internal {
        EtherfiOFTAdapterUpgradeable a = EtherfiOFTAdapterUpgradeable(c.oft);
        uint32 aggregateEid = a.AGGREGATE_INBOUND_EID();
        (,, uint256 cap, uint256 window) = a.inboundRateLimits(aggregateEid);
        (,, uint256 laneCap, ) = a.inboundRateLimits(c.peerEid);
        assertGe(cap, laneCap, "aggregate below a single lane");
        assertEq(window, 4 hours, "aggregate window");
        emit log_named_decimal_uint("aggregate inbound cap (weETH)", cap, 18);

        // the receives earlier in this test are already in flight on the shared cap: leave room for 1.5 weETH,
        // then let two lanes together go past it while each stays far under its own lane limit
        (uint256 inFlight, ) = a.getAmountCanBeReceived(aggregateEid);
        assertGt(inFlight, 0, "earlier receives did not count against the aggregate cap");
        PairwiseRateLimiter.RateLimitConfig[] memory cfg = new PairwiseRateLimiter.RateLimitConfig[](1);
        cfg[0] = PairwiseRateLimiter.RateLimitConfig(aggregateEid, inFlight + 1.5 ether, window);
        vm.prank(_owner(c));
        a.setInboundRateLimits(cfg);
        uint32 opEid = 30111;
        (bool ok, ) = _receiveFrom(c, c.peerEid, user2, 1 ether);
        assertTrue(ok, "first lane under the aggregate cap");
        (, uint256 opRoom) = a.getAmountCanBeReceived(opEid);
        assertGt(opRoom, 1 ether, "second lane has room of its own");
        bytes memory err;
        (ok, err) = _receiveFrom(c, opEid, user2, 1 ether);
        assertFalse(ok, "two lanes together went past the aggregate cap");
        assertEq(bytes4(err), PairwiseRateLimiter.InboundRateLimitExceeded.selector, "aggregate revert");
        (ok, ) = _receiveFrom(c, opEid, user2, 0.5 ether);
        assertTrue(ok, "second lane up to what the aggregate cap leaves");
    }

    // ---------------------------------------------------------------------------------------------
    // 4. message operator calls on packets verified by the live receive library
    // ---------------------------------------------------------------------------------------------

    function _verify(Target memory c, uint64 nonce, bytes32 guid, bytes memory message) internal returns (Origin memory origin) {
        return _verifyOn(c, c.peerEid, nonce, guid, message);
    }

    function _verifyOn(Target memory c, uint32 eid, uint64 nonce, bytes32 guid, bytes memory message)
        internal
        returns (Origin memory origin)
    {
        origin = Origin(eid, IOFTCommon(c.oft).peers(eid), nonce);
        (address receiveLib, ) = ILayerZeroEndpointV2(c.endpoint).getReceiveLibrary(c.oft, eid);
        vm.prank(receiveLib);
        ILayerZeroEndpointV2(c.endpoint).verify(origin, c.oft, keccak256(abi.encodePacked(guid, message)));
    }

    function _messageOperatorWorksOnVerifiedPackets(Target memory c) internal {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(c.endpoint);
        OFTControls oft = OFTControls(c.oft);
        bytes32 peer = IOFTCommon(c.oft).peers(c.peerEid);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(user2))), uint64(1e6));
        uint64 n = ep.inboundNonce(c.oft, c.peerEid, peer);

        // only the role holder reaches the endpoint
        vm.prank(_owner(c));
        vm.expectRevert();
        oft.nilify(c.peerEid, peer, n + 1, bytes32(0));
        address operator = _policyAddress(c, "messageOperator");

        // skip belongs to the LayerZero delegate, which calls the endpoint directly
        vm.prank(_owner(c));
        ep.skip(c.oft, c.peerEid, peer, n + 1);
        assertEq(ep.lazyInboundNonce(c.oft, c.peerEid, peer), n + 1, "skip by the delegate");

        // nilify: a verified packet becomes unexecutable
        _verify(c, n + 2, bytes32("nilify"), message);
        vm.prank(operator);
        oft.nilify(c.peerEid, peer, n + 2, keccak256(abi.encodePacked(bytes32("nilify"), message)));
        assertEq(ep.inboundPayloadHash(c.oft, c.peerEid, peer, n + 2), NIL_PAYLOAD_HASH, "nilify");

        // clear: a verified packet is dropped without crediting the recipient
        uint256 user2Before = _balance(c, user2);
        Origin memory origin = _verify(c, n + 3, bytes32("clear"), message);
        vm.prank(operator);
        oft.clear(origin, bytes32("clear"), message);
        assertEq(ep.inboundPayloadHash(c.oft, c.peerEid, peer, n + 3), bytes32(0), "clear");
        assertEq(ep.lazyInboundNonce(c.oft, c.peerEid, peer), n + 3, "clear moves the lazy nonce");
        assertEq(_balance(c, user2), user2Before, "clear credited the recipient");

        // burn: a verified packet at or below the lazy nonce is removed for good
        _verify(c, n + 4, bytes32("burn"), message);
        origin = _verify(c, n + 5, bytes32("after"), message);
        vm.prank(operator);
        oft.clear(origin, bytes32("after"), message);
        vm.prank(operator);
        oft.burn(c.peerEid, peer, n + 4, keccak256(abi.encodePacked(bytes32("burn"), message)));
        assertEq(ep.inboundPayloadHash(c.oft, c.peerEid, peer, n + 4), bytes32(0), "burn");
        assertEq(_balance(c, user2), user2Before, "burn credited the recipient");
    }

    // ---------------------------------------------------------------------------------------------
    // 5. UNPAUSER: revoke a pauser, block a pathway
    // ---------------------------------------------------------------------------------------------

    function _hasPauser(Target memory c, address who) internal view returns (bool) {
        if (c.adapter) return EtherfiOFTAdapterUpgradeable(c.oft).hasRole(keccak256("PAUSER_ROLE"), who);
        return EtherfiOFTUpgradeable(c.oft).hasRole(who, 2);
    }

    function _revokePauserWorks(Target memory c) internal {
        address pauser = _policyAddress(c, "pauser");
        address unpauser = _policyAddress(c, "unpauser");
        address blacklister = _policyAddress(c, "blacklister");
        assertTrue(_hasPauser(c, pauser), "policy pauser holds PAUSER");

        // only the UNPAUSER: the pauser and the owner timelock cannot use it
        address[2] memory notUnpauser = [pauser, _owner(c)];
        for (uint256 i = 0; i < notUnpauser.length; i++) {
            vm.prank(notUnpauser[i]);
            (bool ok, ) = c.oft.call(abi.encodeWithSignature("revokePauser(address)", pauser));
            assertFalse(ok, "revokePauser by a non-UNPAUSER");
        }
        vm.prank(unpauser);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.NotPauser.selector, user));
        EtherfiOFTUpgradeable(c.oft).revokePauser(user);

        vm.prank(unpauser);
        EtherfiOFTUpgradeable(c.oft).revokePauser(pauser);
        assertFalse(_hasPauser(c, pauser), "pauser kept PAUSER");
        if (c.adapter) {
            EtherfiOFTAdapterUpgradeable a = EtherfiOFTAdapterUpgradeable(c.oft);
            assertTrue(a.hasRole(a.UNPAUSER_ROLE(), unpauser), "unpauser kept");
            assertTrue(a.hasRole(a.BLACKLISTER_ROLE(), blacklister), "blacklister kept");
        } else {
            assertTrue(EtherfiOFTUpgradeable(c.oft).hasRole(unpauser, 3), "unpauser kept");
            assertTrue(EtherfiOFTUpgradeable(c.oft).hasRole(blacklister, 4), "blacklister kept");
        }

        vm.prank(pauser);
        (bool paused, ) = c.oft.call(abi.encodeCall(EtherfiOFTUpgradeable.pauseBridge, ()));
        assertFalse(paused, "revoked pauser paused the bridge");
        vm.prank(pauser);
        (paused, ) = c.oft.call(abi.encodeCall(OFTControls.setLanePaused, (c.peerEid, true)));
        assertFalse(paused, "revoked pauser paused a lane");
        address secondPauser = vm.parseJsonAddressArray(policy, _policyKey(c, "pauser"))[1];
        vm.prank(secondPauser);
        OFTControls(c.oft).setLanePaused(c.peerEid, true);
        assertTrue(OFTControls(c.oft).isLanePaused(c.peerEid), "the second pauser still pauses");
        vm.prank(unpauser);
        OFTControls(c.oft).setLanePaused(c.peerEid, false);
        (bool ok, ) = _send(c, user, 0.1 ether);
        assertTrue(ok, "send after the revoke");
    }

    /// @dev A registry lane other than the test lane that has a peer and room both ways.
    function _otherLane(Target memory c) internal view returns (uint32) {
        string memory chains = vm.readFile("registry/chains.json");
        string[] memory names = vm.parseJsonKeys(chains, "$");
        for (uint256 i = 0; i < names.length; i++) {
            uint32 eid = uint32(vm.parseJsonUint(chains, string.concat(".", names[i], ".L2_EID")));
            if (eid == c.peerEid || IOFTCommon(c.oft).peers(eid) == bytes32(0)) continue;
            (, uint256 canSend) = EtherfiOFTUpgradeable(c.oft).getAmountCanBeSent(eid);
            (, uint256 canReceive) = EtherfiOFTUpgradeable(c.oft).getAmountCanBeReceived(eid);
            if (canSend >= 0.1 ether && canReceive >= 0.1 ether) return eid;
        }
        revert("no second live lane");
    }

    /// @dev Delivers a verified packet through the real endpoint, as an executor would.
    function _execute(Target memory c, Origin memory origin, bytes32 guid, bytes memory message) internal returns (bool ok) {
        (ok, ) = c.endpoint.call(abi.encodeCall(ILayerZeroEndpointV2.lzReceive, (origin, c.oft, guid, message, "")));
    }

    function _packet() internal view returns (bytes memory) {
        return abi.encodePacked(bytes32(uint256(uint160(user2))), uint64(1e6));
    }

    function _blockPathwayWorks(Target memory c) internal {
        assertEq(OFTControls(c.oft).BLOCKED_LIB(), c.blockedLib, "implementation BLOCKED_LIB");
        assertTrue(ILayerZeroEndpointV2(c.endpoint).isRegisteredLibrary(c.blockedLib), "BLOCKED_LIB registered");
        vm.prank(_owner(c));
        vm.expectRevert();
        OFTControls(c.oft).blockPathway(c.peerEid);

        // two packets verified by the live receive library before the block
        bytes32 peer = IOFTCommon(c.oft).peers(c.peerEid);
        uint64 n = ILayerZeroEndpointV2(c.endpoint).inboundNonce(c.oft, c.peerEid, peer);
        _verify(c, n + 1, bytes32("before1"), _packet());
        _verify(c, n + 2, bytes32("before2"), _packet());

        (address oldSendLib, address oldReceiveLib) = _blockAndCheck(c, n);
        _verifiedPacketsStillExecute(c, n);
        _otherLaneWorks(c);
        _delegateRestores(c, n, oldSendLib, oldReceiveLib);
    }

    /// @dev After the block nothing new is verified or sent on the lane.
    function _blockAndCheck(Target memory c, uint64 n) internal returns (address oldSendLib, address oldReceiveLib) {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(c.endpoint);
        oldSendLib = ep.getSendLibrary(c.oft, c.peerEid);
        (oldReceiveLib, ) = ep.getReceiveLibrary(c.oft, c.peerEid);
        MessagingFee memory fee = EtherfiOFTUpgradeable(c.oft).quoteSend(_sendParam(c.peerEid, 0.1 ether), false);

        vm.prank(_policyAddress(c, "unpauser"));
        OFTControls(c.oft).blockPathway(c.peerEid);
        assertEq(ep.getSendLibrary(c.oft, c.peerEid), c.blockedLib, "send library");
        (address receiveLib, bool isDefault) = ep.getReceiveLibrary(c.oft, c.peerEid);
        assertEq(receiveLib, c.blockedLib, "receive library");
        assertFalse(isDefault, "receive library is the OApp's own");
        assertFalse(ep.isValidReceiveLibrary(c.oft, c.peerEid, oldReceiveLib), "old receive library still valid");

        Origin memory next = Origin(c.peerEid, IOFTCommon(c.oft).peers(c.peerEid), n + 3);
        vm.prank(oldReceiveLib);
        vm.expectRevert(Errors.LZ_InvalidReceiveLibrary.selector);
        ep.verify(next, c.oft, keccak256("after"));

        (bool ok, ) = c.oft.staticcall(abi.encodeCall(IOFT.quoteSend, (_sendParam(c.peerEid, 0.1 ether), false)));
        assertFalse(ok, "quoteSend on a blocked lane");
        vm.deal(user, fee.nativeFee + 1 ether);
        vm.prank(user);
        (ok, ) = c.oft.call{value: fee.nativeFee}(abi.encodeCall(IOFT.send, (_sendParam(c.peerEid, 0.1 ether), fee, user)));
        assertFalse(ok, "send on a blocked lane");
    }

    /// @dev Packets verified before the block still execute; the lane pause is what holds them.
    function _verifiedPacketsStillExecute(Target memory c, uint64 n) internal {
        bytes32 peer = IOFTCommon(c.oft).peers(c.peerEid);
        uint256 before = _balance(c, user2);
        assertTrue(_execute(c, Origin(c.peerEid, peer, n + 1), bytes32("before1"), _packet()), "executes after block");
        assertEq(_balance(c, user2) - before, 1 ether, "verified packet credited");

        address pauser = _policyAddress(c, "pauser");
        vm.prank(_owner(c));
        if (c.adapter) EtherfiOFTAdapterUpgradeable(c.oft).grantRole(keccak256("PAUSER_ROLE"), pauser);
        else EtherfiOFTUpgradeable(c.oft).setRole(pauser, 2, true);
        vm.prank(pauser);
        OFTControls(c.oft).setLanePaused(c.peerEid, true);
        Origin memory second = Origin(c.peerEid, peer, n + 2);
        assertFalse(_execute(c, second, bytes32("before2"), _packet()), "verified packet executed on a paused lane");
        vm.prank(_policyAddress(c, "unpauser"));
        OFTControls(c.oft).setLanePaused(c.peerEid, false);
        assertTrue(_execute(c, second, bytes32("before2"), _packet()), "verified packet after the lane unpause");
    }

    function _otherLaneWorks(Target memory c) internal {
        uint32 other = _otherLane(c);
        bytes32 otherPeer = IOFTCommon(c.oft).peers(other);
        uint64 nonce = ILayerZeroEndpointV2(c.endpoint).inboundNonce(c.oft, other, otherPeer) + 1;
        Origin memory o = _verifyOn(c, other, nonce, bytes32("other"), _packet());
        uint256 before = _balance(c, user2);
        assertTrue(_execute(c, o, bytes32("other"), _packet()), "inbound on another lane");
        assertEq(_balance(c, user2) - before, 1 ether, "other lane credited");
        (bool ok, ) = _sendTo(c, other, user, 0.1 ether);
        assertTrue(ok, "send on another lane");
    }

    /// @dev Only the delegate (the owner timelock) sets the libraries back.
    function _delegateRestores(Target memory c, uint64 n, address oldSendLib, address oldReceiveLib) internal {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(c.endpoint);
        assertEq(IEndpointDelegates(c.endpoint).delegates(c.oft), _owner(c), "delegate is the owner timelock");
        vm.startPrank(_owner(c));
        ep.setSendLibrary(c.oft, c.peerEid, oldSendLib);
        ep.setReceiveLibrary(c.oft, c.peerEid, oldReceiveLib, 0);
        vm.stopPrank();
        (bool ok, ) = _send(c, user, 0.1 ether);
        assertTrue(ok, "send after the delegate restores the libraries");
        _verify(c, n + 3, bytes32("restored"), _packet());
    }
}
