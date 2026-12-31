// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import "forge-std/StdJson.sol";
import {ChainFork} from "./base/ChainFork.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessagingFee, Origin } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import { IOFT, SendParam } from "@layerzerolabs/lz-evm-oapp-v2/contracts/oft/interfaces/IOFT.sol";

/// @dev Minimal surface of the LayerZero EndpointV2 config reader.
interface IEndpointConfig {
    function getConfig(address _oapp, address _lib, uint32 _eid, uint32 _configType)
        external
        view
        returns (bytes memory);
}

interface IOFTPeers {
    function peers(uint32 eid) external view returns (bytes32);
}

interface ILzReceiver {
    function lzReceive(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address executor,
        bytes calldata extraData
    ) external payable;
}

/// @dev ULN config type 2 (CONFIG_TYPE_ULN).
struct UlnConfig {
    uint64 confirmations;
    uint8 requiredDVNCount;
    uint8 optionalDVNCount;
    uint8 optionalDVNThreshold;
    address[] requiredDVNs;
    address[] optionalDVNs;
}

// Post-execution verification of the Canary->P2P DVN swap, on a live fork of every chain in the
// mesh. The swap has landed on-chain, so there is nothing left to replay: this asserts the
// end state instead.
//
// Per chain:
//   1. the exact queued batch is Done on the timelock — the config came from governance, and the
//      bytes that executed are the bytes the 3CP proposed;
//   2. every in-scope pathway is a clean 4-of-4 at 45 confirmations on BOTH the send and the
//      receive library, containing P2P and no longer containing Canary, with the optional DVNs
//      that `optionalSendDvns` in registry/policy.json lists for that send, and none elsewhere;
//   3. peers are untouched — a DVN swap must not sever a pathway;
//   4. the bridge still works: weETH sends out, the send bills the NEW DVN set, weETH credits in.
//
// In-flight drainage is a cross-chain nonce comparison and cannot be asserted from a single fork;
// `node tools/inflight-check.mjs --dvn` covers it.
//
// Reads WEETH_RPC_<chain>, or the registry RPC. Monad needs `--network monad`.
contract DvnCanaryToP2PTest is ChainFork {
    using stdJson for string;

    uint32 constant CONFIG_TYPE_ULN = 2;
    uint64 constant EXPECTED_CONFIRMATIONS = 45;
    uint8 constant EXPECTED_REQUIRED_COUNT = 4;

    string json;
    string policy;

    function setUp() public {
        json = vm.readFile("test/fixtures/dvn-canary-to-p2p.json");
        policy = vm.readFile("registry/policy.json");
    }

    // One test per chain: a single test body forking all 12 chains exhausts EVM memory.
    function test_01_ethereum() public { _check(0); }
    function test_02_base() public { _check(1); }
    function test_03_op() public { _check(2); }
    function test_04_bnb() public { _check(3); }
    function test_05_linea() public { _check(4); }
    function test_06_unichain() public { _check(5); }
    function test_07_avax() public { _check(6); }
    function test_08_hyperEVM() public { _check(7); }
    function test_09_plasma() public { _check(8); }
    function test_10_ink() public { _check(9); }
    function test_11_monad() public { _check(10); }
    function test_12_robinhood() public { _check(11); }

    function _check(uint256 i) internal {
        uint256 checked = _runChain(i);
        assertGt(checked, 0, "no pathways checked");
        emit log_named_uint("pathway configs asserted (send+receive)", checked);
    }

    function _base(uint256 i) internal pure returns (string memory) {
        return string.concat(".chains[", vm.toString(i), "]");
    }

    struct Cfg {
        string name;
        address safe;
        address timelock;
        address endpoint;
        address oft;
        address sendLib;
        address recvLib;
        address canary;
        address p2p;
        uint256 delaySec;
        address[] expected;
        uint256[] eids;
    }

    function _load(uint256 i) internal view returns (Cfg memory c) {
        string memory p = _base(i);
        c.name = json.readString(string.concat(p, ".name"));
        c.safe = json.readAddress(string.concat(p, ".safe"));
        c.timelock = json.readAddress(string.concat(p, ".timelock"));
        c.endpoint = json.readAddress(string.concat(p, ".endpoint"));
        c.oft = json.readAddress(string.concat(p, ".oft"));
        c.sendLib = json.readAddress(string.concat(p, ".sendLib"));
        c.recvLib = json.readAddress(string.concat(p, ".recvLib"));
        c.canary = json.readAddress(string.concat(p, ".canary"));
        c.p2p = json.readAddress(string.concat(p, ".p2p"));
        c.delaySec = json.readUint(string.concat(p, ".delaySec"));
        c.expected = json.readAddressArray(string.concat(p, ".expectedDVNs"));
        c.eids = json.readUintArray(string.concat(p, ".eids"));
    }

    /// The optional DVNs a ULN config must hold.
    struct OptionalDvns {
        uint256 count;
        uint256 threshold;
        address[] dvns;
    }

    function _noOptionalDvns() internal pure returns (OptionalDvns memory none) {}

    /// `optionalSendDvns` in registry/policy.json for sends from `chain` to `eid`. None when it lists no such lane.
    function _optionalSendDvns(string memory chain, uint32 eid) internal view returns (OptionalDvns memory o) {
        string memory entry = string.concat(".optionalSendDvns.", chain);
        if (!vm.keyExistsJson(policy, entry)) return o;
        uint256[] memory eids = policy.readUintArray(string.concat(entry, ".eids"));
        for (uint256 i = 0; i < eids.length; i++) {
            if (eids[i] != eid) continue;
            o.count = policy.readUint(string.concat(entry, ".optionalDVNCount"));
            o.threshold = policy.readUint(string.concat(entry, ".optionalDVNThreshold"));
            o.dvns = policy.readAddressArray(string.concat(entry, ".dvns"));
        }
    }

    function _runChain(uint256 i) internal returns (uint256 asserted) {
        string memory p = _base(i);
        _fork(json.readString(string.concat(p, ".name")));
        assertEq(block.chainid, json.readUint(string.concat(p, ".chainId")), "wrong fork chainid");

        Cfg memory c = _load(i);

        // --- the swap reached chain through governance, as the exact bytes that were proposed
        _assertExecutedViaTimelock(c, p);

        // --- end state: clean 4-of-4, P2P in, Canary out, sorted, on both libs
        for (uint256 k = 0; k < c.eids.length; k++) {
            uint32 eid = uint32(c.eids[k]);
            _assertFinal(c, c.sendLib, eid, "send", _optionalSendDvns(c.name, eid));
            _assertFinal(c, c.recvLib, eid, "recv", _noOptionalDvns());
            _assertPeerIntact(c, eid);
            asserted += 2;
        }

        // --- the bridge still works, and the send actually pays P2P
        _assertBridgeWorks(c, uint32(c.eids[0]));

        emit log_named_string("OK", c.name);
    }

    /// The queued `executeBatch` bytes hash to a timelock operation that is DONE on-chain.
    /// This is what distinguishes "the config happens to look right" from "the 3CP we reviewed is
    /// what landed": a hand-rolled setConfig from some other sender would leave this operation
    /// unscheduled, and a still-pending operation means the swap has not actually executed.
    function _assertExecutedViaTimelock(Cfg memory c, string memory p) internal {
        bytes memory executeData = json.readBytes(string.concat(p, ".executeData"));

        // strip the 4-byte executeBatch selector to recover the operation arguments
        bytes memory args = new bytes(executeData.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = executeData[i + 4];
        }
        (
            address[] memory targets,
            uint256[] memory values,
            bytes[] memory payloads,
            bytes32 predecessor,
            bytes32 salt
        ) = abi.decode(args, (address[], uint256[], bytes[], bytes32, bytes32));

        assertGt(targets.length, 0, string.concat(c.name, ": queued batch has no targets"));

        bytes32 id = _timelockBytes32(
            c,
            abi.encodeWithSignature(
                "hashOperationBatch(address[],uint256[],bytes[],bytes32,bytes32)",
                targets,
                values,
                payloads,
                predecessor,
                salt
            ),
            "hashOperationBatch"
        );

        assertTrue(
            _timelockBool(c, abi.encodeWithSignature("isOperationDone(bytes32)", id), "isOperationDone"),
            string.concat(c.name, ": queued batch is not Done on the timelock - the swap did not execute")
        );
        assertFalse(
            _timelockBool(c, abi.encodeWithSignature("isOperationPending(bytes32)", id), "isOperationPending"),
            string.concat(c.name, ": queued batch is still Pending on the timelock")
        );

        // Negative control: an id this timelock never saw must read as not-Done. Without it, a
        // timelock that returned true for everything would make the assertions above vacuous.
        assertFalse(
            _timelockBool(
                c,
                abi.encodeWithSignature("isOperationDone(bytes32)", keccak256(abi.encode(id, "never-queued"))),
                "isOperationDone(control)"
            ),
            string.concat(c.name, ": timelock reports an unqueued operation as Done")
        );
    }

    function _timelockCall(Cfg memory c, bytes memory data, string memory what)
        private
        view
        returns (bytes memory ret)
    {
        bool ok;
        (ok, ret) = c.timelock.staticcall(data);
        require(ok, string.concat(c.name, ": timelock ", what, " call failed"));
        require(ret.length >= 32, string.concat(c.name, ": timelock ", what, " returned no word"));
    }

    function _timelockBytes32(Cfg memory c, bytes memory data, string memory what)
        private
        view
        returns (bytes32)
    {
        return abi.decode(_timelockCall(c, data, what), (bytes32));
    }

    function _timelockBool(Cfg memory c, bytes memory data, string memory what) private view returns (bool) {
        return abi.decode(_timelockCall(c, data, what), (bool));
    }

    /// A DVN swap reconfigures verification, not routing. A zeroed peer here would mean the swap
    /// severed a pathway as a side effect and every message on it would strand.
    function _assertPeerIntact(Cfg memory c, uint32 eid) internal view {
        assertTrue(
            IOFTPeers(c.oft).peers(eid) != bytes32(0),
            string.concat(c.name, ": peer for eid ", vm.toString(uint256(eid)), " is zero")
        );
    }

    /// Send weETH out and receive weETH in on a live fork, then prove from the `DVNFeePaid` event
    /// that the send paid the new DVN set. Config reads alone cannot show that LayerZero actually
    /// assigns and pays P2P at send time.
    function _assertBridgeWorks(Cfg memory c, uint32 dstEid) internal {
        address token = IOFT(c.oft).token();
        address sender = vm.addr(0x5e7d);
        uint256 amount = 1e15; // 0.001 weETH; a multiple of 1e12 so no shared-decimal dust is lost

        // ---- outbound
        deal(token, sender, amount);
        vm.prank(sender);
        IERC20(token).approve(c.oft, amount);

        SendParam memory p = SendParam({
            dstEid: dstEid,
            to: bytes32(uint256(uint160(sender))),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: "",
            composeMsg: "",
            oftCmd: ""
        });

        MessagingFee memory fee = IOFT(c.oft).quoteSend(p, false);
        assertGt(fee.nativeFee, 0, string.concat(c.name, ": quoteSend returned a zero fee"));

        uint256 beforeBal = IERC20(token).balanceOf(sender);
        vm.deal(sender, fee.nativeFee);
        vm.recordLogs();
        vm.prank(sender);
        IOFT(c.oft).send{value: fee.nativeFee}(p, fee, sender);

        assertEq(
            IERC20(token).balanceOf(sender),
            beforeBal - amount,
            string.concat(c.name, ": sender was not debited")
        );

        _assertPaidNewDvnSet(c, dstEid);

        // ---- inbound: endpoint-gated credit, proves the mint path still works post-swap
        address recipient = vm.addr(0xbabe);
        uint256 recipientBefore = IERC20(token).balanceOf(recipient);
        bytes32 srcPeer = IOFTPeers(c.oft).peers(dstEid);
        bytes memory message = abi.encodePacked(bytes32(uint256(uint160(recipient))), uint64(amount / 1e12));
        Origin memory origin = Origin({ srcEid: dstEid, sender: srcPeer, nonce: 1 });

        vm.prank(c.endpoint);
        ILzReceiver(c.oft).lzReceive(origin, keccak256("dvn-swap-test"), message, address(0), "");

        assertGt(
            IERC20(token).balanceOf(recipient),
            recipientBefore,
            string.concat(c.name, ": recipient was not credited on inbound")
        );
    }

    /// Scan the recorded logs for `DVNFeePaid(address[],address[],uint256[])` and assert the
    /// required set LayerZero actually billed is the post-swap set, P2P in and Canary out, and that
    /// the optional set is the one registry/policy.json lists for the lane.
    function _assertPaidNewDvnSet(Cfg memory c, uint32 dstEid) internal {
        bytes32 topic = keccak256("DVNFeePaid(address[],address[],uint256[])");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != topic) continue;
            found = true;
            (address[] memory required, address[] memory optional, uint256[] memory fees) =
                abi.decode(logs[i].data, (address[], address[], uint256[]));

            string memory where =
                string.concat(c.name, " send to eid ", vm.toString(uint256(dstEid)), ": DVNFeePaid");

            assertEq(required.length, 4, string.concat(where, " required count != 4"));
            address[] memory expectedOptional = _optionalSendDvns(c.name, dstEid).dvns;
            assertEq(optional, expectedOptional, string.concat(where, " optional DVNs"));
            assertEq(fees.length, 4 + expectedOptional.length, string.concat(where, " fee count"));

            bool sawP2P;
            for (uint256 j = 0; j < required.length; j++) {
                assertEq(required[j], c.expected[j], string.concat(where, " DVN mismatch"));
                assertTrue(required[j] != c.canary, string.concat(where, " still pays Canary"));
                if (required[j] == c.p2p) sawP2P = true;
                assertGt(fees[j], 0, string.concat(where, " a DVN was paid zero"));
            }
            assertTrue(sawP2P, string.concat(where, " did not pay P2P"));
        }
        assertTrue(found, string.concat(c.name, ": no DVNFeePaid event in the send transaction"));
    }

    function _read(address endpoint, address oft, address lib, uint32 eid)
        internal
        view
        returns (UlnConfig memory u)
    {
        bytes memory raw = IEndpointConfig(endpoint).getConfig(oft, lib, eid, CONFIG_TYPE_ULN);
        u = abi.decode(raw, (UlnConfig));
    }

    function _assertFinal(Cfg memory c, address lib, uint32 eid, string memory tag, OptionalDvns memory optional)
        internal
        view
    {
        UlnConfig memory u = _read(c.endpoint, c.oft, lib, eid);
        address[] memory expected = c.expected;
        address canary = c.canary;
        address p2p = c.p2p;
        string memory where = string.concat(c.name, " ", tag, " eid ", vm.toString(uint256(eid)));

        require(u.confirmations == EXPECTED_CONFIRMATIONS, string.concat(where, ": confirmations != 45"));
        require(u.requiredDVNCount == EXPECTED_REQUIRED_COUNT, string.concat(where, ": requiredDVNCount != 4"));
        assertEq(u.optionalDVNCount, optional.count, string.concat(where, ": optionalDVNCount"));
        assertEq(u.optionalDVNThreshold, optional.threshold, string.concat(where, ": optionalDVNThreshold"));
        assertEq(u.optionalDVNs, optional.dvns, string.concat(where, ": optionalDVNs"));
        require(u.requiredDVNs.length == 4, string.concat(where, ": requiredDVNs length != 4"));

        bool sawP2P;
        for (uint256 j = 0; j < 4; j++) {
            require(u.requiredDVNs[j] == expected[j], string.concat(where, ": DVN mismatch at index"));
            require(u.requiredDVNs[j] != canary, string.concat(where, ": Canary still present"));
            if (u.requiredDVNs[j] == p2p) sawP2P = true;
            // LayerZero reverts LZ_ULN_Unsorted on an unsorted required array
            if (j > 0) {
                require(
                    uint160(u.requiredDVNs[j - 1]) < uint160(u.requiredDVNs[j]),
                    string.concat(where, ": DVNs not sorted ascending")
                );
            }
        }
        require(sawP2P, string.concat(where, ": P2P missing"));
    }
}
