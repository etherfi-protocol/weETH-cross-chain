// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {PairwiseRateLimiter} from "../contracts/PairwiseRateLimiter.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {UpgradeBatch} from "../scripts/oft-controls/UpgradeBatch.s.sol";
import {CheckUpgrade} from "../scripts/oft-controls/CheckUpgrade.s.sol";
import {DeliveryGas} from "../utils/DeliveryGas.sol";
import {InkChain} from "./base/InkChain.sol";

/// @dev The builder with a policy, an output folder and other-chain answers set by the test.
contract UpgradeBatchHarness is UpgradeBatch {
    string internal policyText;
    string internal out;
    uint256 public otherLimit = 1000 ether;
    uint128 public otherGas = 170_000;

    constructor(string memory _policy, string memory _out) {
        policyText = _policy;
        out = _out;
    }

    function setOther(uint256 limit, uint128 gasLimit) external {
        (otherLimit, otherGas) = (limit, gasLimit);
    }

    function _readPolicy() internal view override returns (string memory) {
        return policyText;
    }

    function _outDir() internal view override returns (string memory) {
        return out;
    }

    function _callOther(string memory, address, bytes memory data) internal view override returns (bytes memory) {
        if (bytes4(data) == bytes4(keccak256("enforcedOptions(uint32,uint16)"))) {
            return abi.encode(DeliveryGas.encode(otherGas));
        }
        return abi.encode(uint256(0), uint256(0), otherLimit, uint256(4 hours));
    }
}

/// @notice The upgrade builder and the post-upgrade check on a local copy of Ink. No RPC needed.
contract OFTControlsScriptsTest is InkChain {
    string constant POLICY = "registry/oft-controls.json";
    string constant EOA_PAUSER_LIST =
        '"0x9AF1298993DC1f397973C62A5D47a284CF76844D",\n      "0x7a00657a45420044bc526B90Ad667aFfaee0A868"';

    address newImpl;

    function setUp() public {
        // the implementation before the upgrade: any build with another code hash
        _deployInk(address(new EtherfiOFTUpgradeable(_inkEndpoint(), makeAddr("otherLib"))));
        newImpl = address(new EtherfiOFTUpgradeable(address(endpoint), blockedLib));
    }

    function _inkEndpoint() internal returns (address where) {
        where = vm.parseJsonAddress(vm.readFile("registry/chains.json"), ".ink.L2_ENDPOINT");
        deployCodeTo("OFTEndpointMock.sol:OFTEndpointMock", abi.encode(uint32(30339)), where);
    }

    function _out(string memory name) internal pure returns (string memory) {
        return string.concat("cache/oft-controls-test/", name);
    }

    function _builder(string memory name) internal returns (UpgradeBatchHarness) {
        return new UpgradeBatchHarness(vm.readFile(POLICY), _out(name));
    }

    /// @dev A builder on the policy with one piece of text replaced.
    function _builderWith(string memory name, string memory from, string memory to)
        internal
        returns (UpgradeBatchHarness)
    {
        string memory text = vm.readFile(POLICY);
        string memory changed = vm.replace(text, from, to);
        assertTrue(keccak256(bytes(text)) != keccak256(bytes(changed)), "policy text not found");
        return new UpgradeBatchHarness(changed, _out(name));
    }

    function _files(string memory name) internal pure returns (string memory schedule, string memory execute) {
        schedule = string.concat(_out(name), "/ink-upgrade-schedule.json");
        execute = string.concat(_out(name), "/ink-upgrade-execute.json");
    }

    function _assertNoFiles(string memory name) internal {
        (string memory schedule, string memory execute) = _files(name);
        assertFalse(vm.exists(schedule), "schedule file written");
        assertFalse(vm.exists(execute), "execute file written");
    }

    function _upgrade(string memory name) internal {
        _builder(name).build("ink", newImpl);
        (string memory schedule, string memory execute) = _files(name);
        _sendSafeFile(schedule);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _sendSafeFile(execute);
    }

    // ---------------------------------------------------------------------------------------------
    // a correct build
    // ---------------------------------------------------------------------------------------------

    function test_Build_BundlesProduceThePolicyState() public {
        _upgrade("correct");
        assertEq(oft.roleHolders(2).length, 2, "two pausers");
        assertTrue(oft.hasRole(PAUSER_EOA, 2) && oft.hasRole(SAFE, 2), "pausers");
        assertTrue(oft.hasRole(SAFE, 6), "message operator");
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Blacklist), "mode");
        assertEq(oft.creditRedirectConfig().escrow, SAFE, "escrow");
        assertEq(oft.creditRedirectConfig().allowlist, address(oft), "allowlist");
        // Ethereum needs more than the default, Base does not
        assertEq(DeliveryGas.decode(oft.enforcedOptions(ETH_EID, 1)), 250_000, "gas to Ethereum");
        assertEq(DeliveryGas.decode(oft.enforcedOptions(ETH_EID, 2)), 250_000, "compose gas to Ethereum");
        assertEq(DeliveryGas.decode(oft.enforcedOptions(BASE_EID, 1)), 170_000, "gas to Base");
        new CheckUpgrade().check("ink");
    }

    function test_Build_NeverLowersEnforcedGas() public {
        vm.prank(timelock);
        _setEnforcedGas(ETH_EID, 1_000_000);
        _upgrade("never-lowers");
        assertEq(DeliveryGas.decode(oft.enforcedOptions(ETH_EID, 1)), 1_000_000);
    }

    // ---------------------------------------------------------------------------------------------
    // builds that must stop
    // ---------------------------------------------------------------------------------------------

    function test_Build_WrongImplementationReverts() public {
        // same source and endpoint, another BLOCKED_LIB
        address wrong = address(new EtherfiOFTUpgradeable(address(endpoint), makeAddr("wrongLib")));
        UpgradeBatchHarness builder = _builder("wrong-impl");
        vm.expectRevert("OFT_CONTROLS_IMPL code differs from the local build");
        builder.build("ink", wrong);
    }

    function test_Build_RemovesOldBundlesBeforeItChecks() public {
        (string memory schedule, string memory execute) = _files("stale");
        vm.createDir(_out("stale"), true);
        vm.writeFile(schedule, "{}");
        vm.writeFile(execute, "{}");
        UpgradeBatchHarness builder = _builder("stale");
        try builder.build("ink", address(0xdead)) {
            revert("build passed");
        } catch {}
        _assertNoFiles("stale");
    }

    function test_Build_NoPauserReverts() public {
        UpgradeBatchHarness builder = _builderWith("no-pauser", EOA_PAUSER_LIST, "");
        vm.expectRevert("registry/oft-controls.json leaves no pauser");
        builder.build("ink", newImpl);
    }

    function test_Build_MessageOperatorWithoutCodeReverts() public {
        string memory safe = '"messageOperator": ["0x7a00657a45420044bc526B90Ad667aFfaee0A868"]';
        string memory eoa = '"messageOperator": ["0x9AF1298993DC1f397973C62A5D47a284CF76844D"]';
        UpgradeBatchHarness builder = _builderWith("eoa-operator", safe, eoa);
        vm.expectRevert("messageOperator must be a contract (a Safe)");
        builder.build("ink", newImpl);
    }

    function test_Build_BadEscrowReverts() public {
        string memory safe = '"escrow": "0x7a00657a45420044bc526B90Ad667aFfaee0A868"';
        UpgradeBatchHarness builder =
            _builderWith("escrow-eoa", safe, '"escrow": "0x9AF1298993DC1f397973C62A5D47a284CF76844D"');
        vm.expectRevert("escrow has no code on this chain");
        builder.build("ink", newImpl);

        builder = _builderWith("escrow-oft", safe, string.concat('"escrow": "', vm.toString(address(oft)), '"'));
        vm.expectRevert("escrow is the OFT or the locked token");
        builder.build("ink", newImpl);
    }

    function test_Build_WhitelistModeReverts() public {
        UpgradeBatchHarness builder =
            _builderWith("whitelist", '"allowlistMode": "Blacklist"', '"allowlistMode": "Whitelist"');
        vm.expectRevert("Whitelist mode with an empty whitelist would block every transfer");
        builder.build("ink", newImpl);
    }

    function test_Build_LaneLimitsMustFitTheOtherSide() public {
        UpgradeBatchHarness builder = _builder("limits-low");
        builder.setOther(LIMIT - 1, 170_000);
        vm.expectRevert("ink may send more than this chain accepts: ethereum");
        builder.build("ink", newImpl);

        builder = _builder("limits-high");
        builder.setOther(LIMIT + 1, 170_000);
        vm.expectRevert("this chain may send more than we accept: ethereum");
        builder.build("ink", newImpl);
    }

    function test_Build_LaneWindowMustBeSane() public {
        PairwiseRateLimiter.RateLimitConfig[] memory limits = new PairwiseRateLimiter.RateLimitConfig[](1);
        uint256[3] memory windows = [uint256(0), 30 days + 1, type(uint32).max];
        for (uint256 i = 0; i < windows.length; i++) {
            limits[0] = PairwiseRateLimiter.RateLimitConfig(BASE_EID, LIMIT, windows[i]);
            vm.prank(timelock);
            oft.setInboundRateLimits(limits);
            UpgradeBatchHarness builder = _builder("window");
            vm.expectRevert("inbound lane base window must be 1 second to 30 days");
            builder.build("ink", newImpl);
        }
    }

    function test_Build_PeerOutsideTheRegistryReverts() public {
        vm.startPrank(timelock);
        oft.setPeer(30168, bytes32(uint256(1)));
        // a registry endpoint id with another contract behind it counts too
        oft.setPeer(30111, bytes32(uint256(uint160(makeAddr("not the OP OFT")))));
        vm.stopPrank();
        UpgradeBatchHarness builder = _builder("unknown-peer");
        vm.expectRevert("live peers that registry/chains.json does not list, endpoint ids: 30111, 30168");
        builder.build("ink", newImpl);
    }

    function test_Build_LiveMinterMissingFromPolicyReverts() public {
        address minter = makeAddr("minter");
        vm.prank(timelock);
        oft.setRole(minter, 1, true);
        UpgradeBatchHarness builder = _builder("minter");
        vm.expectRevert(
            bytes(string.concat("live minter missing from registry/oft-controls.json: ", vm.toString(minter)))
        );
        builder.build("ink", newImpl);
    }

    /// @dev An extra live pauser passes the early checks and fails the state check after the simulation.
    function test_Build_WritesNothingWhenTheSimulatedStateIsWrong() public {
        address extra = makeAddr("extraPauser");
        vm.prank(timelock);
        oft.setRole(extra, 2, true);
        UpgradeBatchHarness builder = _builder("simulation");
        try builder.build("ink", newImpl) {
            revert("build passed");
        } catch Error(string memory reason) {
            assertEq(reason, "the simulated upgrade does not match the registry, see FAIL rows");
        }
        _assertNoFiles("simulation");
    }

    // ---------------------------------------------------------------------------------------------
    // the post-upgrade check
    // ---------------------------------------------------------------------------------------------

    function test_Check_FailsBeforeTheUpgrade() public {
        _expectCheckFails("old implementation");
    }

    function test_Check_FailsOnEachWrongValue() public {
        _upgrade("check");
        CheckUpgrade script = new CheckUpgrade();
        script.check("ink");

        bytes[10] memory wrong = [
            abi.encodeCall(oft.setRole, (makeAddr("x"), 1, true)),
            abi.encodeCall(oft.setRole, (SAFE, 2, false)),
            abi.encodeCall(oft.setRole, (SAFE, 6, false)),
            abi.encodeCall(oft.setAllowlistMode, (IAllowlist.AllowlistMode.Open)),
            abi.encodeCall(
                oft.setCreditRedirectConfig,
                (ICreditRedirect.CreditRedirectConfig(address(oft), makeAddr("escrow")))
            ),
            abi.encodeCall(oft.setPeer, (30168, bytes32(uint256(1)))),
            abi.encodeCall(oft.transferOwnership, (makeAddr("owner"))),
            abi.encodeCall(oft.setDelegate, (makeAddr("delegate"))),
            abi.encodeWithSignature("setLanePaused(uint32,bool)", ETH_EID, true),
            abi.encodeWithSignature("pauseBridge()")
        ];
        for (uint256 i = 0; i < wrong.length; i++) {
            uint256 id = vm.snapshotState();
            vm.prank(i < 8 ? timelock : SAFE);
            (bool ok, ) = address(oft).call(wrong[i]);
            assertTrue(ok, string.concat("setup call ", vm.toString(i)));
            _expectCheckFails(vm.toString(i));
            vm.revertToState(id);
        }

        vm.prank(timelock);
        _setEnforcedGas(ETH_EID, 170_000);
        _expectCheckFails("enforced gas");
    }

    function _expectCheckFails(string memory what) internal {
        CheckUpgrade script = new CheckUpgrade();
        try script.check("ink") {
            revert(string.concat("check passed with a wrong value: ", what));
        } catch Error(string memory reason) {
            assertEq(reason, "ink: the upgrade does not match the registry, see FAIL rows", what);
        }
    }
}
