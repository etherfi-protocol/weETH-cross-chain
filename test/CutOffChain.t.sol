// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {CutOffChain} from "../scripts/oft-controls/CutOffChain.s.sol";
import {InkChain} from "./base/InkChain.sol";

contract CutOffChainHarness is CutOffChain {
    string internal out;

    constructor(string memory _out) {
        out = _out;
    }

    function _outDir() internal view override returns (string memory) {
        return out;
    }

    function gasWarning(uint256 balance, uint256 wanted) external view returns (string memory) {
        return _gasWarning(balance, wanted);
    }

    function _gasPrice() internal pure override returns (uint256) {
        return 1 gwei;
    }
}

/// @dev What an OFT without the controls offers: OpenZeppelin roles and a pause for the whole bridge.
contract OFTWithoutControls {
    mapping(bytes32 role => mapping(address account => bool)) public hasRole;
    mapping(uint32 eid => bytes32) public peers;
    bool public paused;

    function setUp(address pauser, uint32 eid) external {
        hasRole[keccak256("PAUSER_ROLE")][pauser] = true;
        peers[eid] = bytes32(uint256(1));
    }

    function pauseBridge() external {
        require(hasRole[keccak256("PAUSER_ROLE")][msg.sender], "not a pauser");
        paused = true;
    }
}

/// @notice CutOffChain.s.sol on a local copy of Ink that runs the controls, cutting off Base. No RPC needed.
contract CutOffChainTest is InkChain {
    function setUp() public {
        _deployInk(address(0));
        vm.prank(timelock);
        oft.setRole(SAFE, 2, true);
    }

    function _run(string memory name) internal returns (CutOffChainHarness script) {
        script = new CutOffChainHarness(string.concat("cache/cut-off-test/", name));
        script.cutOff("ink", BASE_EID);
    }

    function _file(string memory name, string memory step) internal pure returns (string memory) {
        return string.concat("cache/cut-off-test/", name, "/30184/ink-", step, ".json");
    }

    function _blocked() internal view returns (bool) {
        (address receiveLib, ) = endpoint.getReceiveLibrary(address(oft), BASE_EID);
        return endpoint.getSendLibrary(address(oft), BASE_EID) == blockedLib && receiveLib == blockedLib;
    }

    function test_WritesBothSteps_AndTheyWork() public {
        uint256 id = vm.snapshotState();
        _run("both");
        vm.revertToState(id);
        assertFalse(oft.isLanePaused(BASE_EID), "not paused yet");

        // step 1 works from the EOA file and from the Safe file
        string memory eoa = vm.readFile(_file("both", "1-pause-lane-eoa"));
        assertEq(vm.parseJsonAddress(eoa, ".from"), PAUSER_EOA, "sender");
        assertEq(vm.parseJsonString(eoa, ".chainId"), "57073", "chain id");
        id = vm.snapshotState();
        _sendFrom(PAUSER_EOA, eoa, "$");
        assertTrue(oft.isLanePaused(BASE_EID), "paused by the EOA");
        vm.revertToState(id);
        _sendSafeFile(_file("both", "1-pause-lane-safe"));
        assertTrue(oft.isLanePaused(BASE_EID), "paused by the Safe");

        assertFalse(_blocked(), "not blocked yet");
        _sendSafeFile(_file("both", "2-block-libraries-safe"));
        assertTrue(_blocked(), "blocked");
        assertFalse(oft.isLanePaused(ETH_EID), "the other lane is untouched");
    }

    function test_SkipsWhatIsAlreadyDone_AndRemovesOldFiles() public {
        uint256 id = vm.snapshotState();
        _run("skip");
        vm.revertToState(id);
        assertTrue(vm.exists(_file("skip", "1-pause-lane-eoa")), "first run writes step 1");

        vm.prank(PAUSER_EOA);
        oft.setLanePaused(BASE_EID, true);
        id = vm.snapshotState();
        _run("skip");
        vm.revertToState(id);
        assertFalse(vm.exists(_file("skip", "1-pause-lane-eoa")), "step 1 file for a paused lane");
        assertFalse(vm.exists(_file("skip", "1-pause-lane-safe")), "step 1 Safe file for a paused lane");
        assertTrue(vm.exists(_file("skip", "2-block-libraries-safe")), "step 2 is still needed");

        vm.prank(SAFE);
        oft.blockPathway(BASE_EID);
        _run("skip");
        assertFalse(vm.exists(_file("skip", "2-block-libraries-safe")), "step 2 file for a blocked lane");
    }

    function test_OpenGracePeriod_GetsItsOwnFileFromASafeDelegate_AndFailsOtherwise() public {
        address oldLib = makeAddr("oldLib");
        vm.startPrank(address(oft));
        endpoint.setReceiveLibrary(address(oft), BASE_EID, oldLib, 0);
        endpoint.setReceiveLibrary(address(oft), BASE_EID, blockedLib, 100);
        vm.stopPrank();
        string memory end = "2-end-grace-period-safe";

        // the timelock is the delegate: no Safe can send the call, so the run fails and names it
        CutOffChainHarness script = new CutOffChainHarness("cache/cut-off-test/grace");
        try script.cutOff("ink", BASE_EID) {
            revert("a lane with an open grace period counted as cut off");
        } catch Error(string memory reason) {
            string memory call = string.concat(
                vm.toString(timelock), " must call setReceiveLibraryTimeout(", vm.toString(address(oft)), ", 30184, ",
                vm.toString(oldLib), ", 0) on the endpoint ", vm.toString(address(endpoint))
            );
            assertTrue(vm.contains(reason, call), reason);
        }
        assertFalse(vm.exists(_file("grace", end)), "file for a delegate that is not a Safe");
        assertTrue(vm.exists(_file("grace", "1-pause-lane-eoa")), "step 1 is still written");
        assertTrue(vm.exists(_file("grace", "2-block-libraries-safe")), "the send side still needs step 2");

        vm.prank(timelock);
        oft.setDelegate(SAFE);
        uint256 id = vm.snapshotState();
        _run("grace");
        vm.revertToState(id);
        _sendSafeFile(_file("grace", end));
        (, uint256 expiry) = endpoint.receiveLibraryTimeout(address(oft), BASE_EID);
        assertEq(expiry, 0, "the grace period is over");

        // both sides blocked and no open grace period: nothing is left for step 2
        vm.prank(SAFE);
        oft.blockPathway(BASE_EID);
        _run("grace");
        assertFalse(vm.exists(_file("grace", end)), "file for a grace period that is over");
    }

    function test_NoLiveLane_WritesNothing() public {
        vm.prank(timelock);
        oft.setPeer(BASE_EID, bytes32(0));
        _run("no-lane");
        assertFalse(vm.exists(_file("no-lane", "1-pause-lane-eoa")));
    }

    function test_TheChainItselfIsSkipped() public {
        CutOffChainHarness script = new CutOffChainHarness("cache/cut-off-test/self");
        script.cutOff("ink", 30339);
        assertFalse(oft.isLanePaused(30339));
    }

    function test_EndpointIdMustFit32Bits() public {
        CutOffChainHarness script = new CutOffChainHarness("cache/cut-off-test/bad-eid");
        vm.expectRevert("COMPROMISED_EID is not an endpoint id");
        script.cutOff("ink", 0);
        vm.expectRevert("COMPROMISED_EID is not an endpoint id");
        script.cutOff("ink", uint256(type(uint32).max) + 1 + BASE_EID);
    }

    function test_WarnsWhenThePauserHasTooLittleGas() public {
        CutOffChainHarness script = _run("gas");
        assertEq(script.gasWarning(0, 100), "WARNING: this PAUSER has NO GAS on ink and cannot pause. Fund it first.");
        assertEq(
            script.gasWarning(99, 100), "WARNING: this PAUSER is low on gas on ink. Ten pauses need about 100 wei."
        );
        assertEq(script.gasWarning(100, 100), "");
    }

    function test_NoSafeUnpauser_Reverts() public {
        vm.startPrank(timelock);
        oft.setRole(SAFE, 3, false);
        oft.setRole(PAUSER_EOA, 3, true);
        vm.stopPrank();
        CutOffChainHarness script = new CutOffChainHarness("cache/cut-off-test/no-unpauser");
        vm.expectRevert("ink: no Safe holds UNPAUSER");
        script.cutOff("ink", BASE_EID);
    }

    function test_ChainWithoutControls_WritesTheWholeBridgePause_AndFails() public {
        vm.etch(address(oft), type(OFTWithoutControls).runtimeCode);
        OFTWithoutControls old = OFTWithoutControls(address(oft));
        old.setUp(PAUSER_EOA, BASE_EID);
        CutOffChainHarness script = new CutOffChainHarness("cache/cut-off-test/old");
        try script.cutOff("ink", BASE_EID) {
            revert("a chain without the controls counted as cut off");
        } catch Error(string memory reason) {
            assertEq(reason, "ink: no lane pause here, only the whole-bridge pause is available");
        }
        assertFalse(vm.exists(_file("old", "1-pause-lane-eoa")), "lane pause for a chain without one");
        assertFalse(old.paused());
        _sendFrom(PAUSER_EOA, vm.readFile(_file("old", "1-pause-whole-bridge-eoa")), "$");
        assertTrue(old.paused(), "the fallback pauses the bridge");
    }
}
