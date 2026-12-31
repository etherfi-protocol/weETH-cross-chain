// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {ControlsBase, console} from "./ControlsBase.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMessageLibManager} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";

/**
 * @notice Prepares the transactions that cut one chain off from the weETH OFT on another chain. Reads everything
 * live, simulates every call on the fork from its real sender, writes the files and never broadcasts.
 *
 *   TARGET_CHAIN=base COMPROMISED_EID=30111 forge script scripts/oft-controls/CutOffChain.s.sol --rpc-url <rpc>
 *
 * scripts/oft-controls/cut-off-chain.sh runs it for every registry chain. For zkSync, leave out --rpc-url: forge
 * cannot fork it, so the script reads and simulates through eth_call.
 *
 * Step 1 pauses the lane. Any PAUSER can send it. Step 2 is a Safe transaction from the UNPAUSER that switches the
 * lane's LayerZero libraries to BLOCKED_LIB. When the lane was already on BLOCKED_LIB, its previous receive library
 * can still have an open grace period, and only the LayerZero delegate can end that. The script writes the file for a
 * delegate that is a Safe. For any other delegate it prints the call and reverts, after the other files are written.
 * A chain that does not run the OFT controls has no lane pause: the script
 * writes the whole-bridge pause instead and reverts, so the run does not count that chain as cut off.
 *
 * Files go to <CUT_OFF_OUT>/<COMPROMISED_EID>/ (default output/cut-off).
 */
contract CutOffChain is ControlsBase {
    /// @dev Rounded up from a measured lane pause. An EOA pauser should hold gas for ten of them.
    uint256 internal constant PAUSE_GAS = 100_000;
    uint256 internal constant WANTED_PAUSES = 10;

    uint32 internal eid;

    function run() external {
        cutOff(vm.envString("TARGET_CHAIN"), vm.envUint("COMPROMISED_EID"));
    }

    function cutOff(string memory chain, uint256 compromisedEid) public {
        require(compromisedEid != 0 && compromisedEid <= type(uint32).max, "COMPROMISED_EID is not an endpoint id");
        eid = uint32(compromisedEid);
        _load(chain);
        _removeFiles();
        console.log("chain %s, OFT %s, lane %s", chain, target.oft, eid);
        if (target.eid == eid) return console.log("RESULT SKIPPED: this is the chain being cut off");
        if (_peer(eid) == bytes32(0)) return console.log("RESULT NO LANE: no live peer for this endpoint id");

        vm.createDir(_folder(), true);
        (address[] memory pausers, ) = _liveHolders(_roles()[1]);
        require(pausers.length != 0, string.concat(chain, ": no live PAUSER found"));
        _reportPausers(pausers);

        (bool upgraded, ) = _read(target.oft, abi.encodeWithSignature("isLanePaused(uint32)", eid));
        if (!upgraded) {
            _pauseBridge(pausers);
            _noteNativeMinting(pausers[0]);
            revert(string.concat(chain, ": no lane pause here, only the whole-bridge pause is available"));
        }
        _pauseLane(pausers);
        _blockLibraries();
        _noteNativeMinting(pausers[0]);
        _endGracePeriod();
        console.log("RESULT READY");
    }

    // ---------------------------------------------------------------------------------------------
    // steps
    // ---------------------------------------------------------------------------------------------

    function _pauseLane(address[] memory pausers) private {
        if (_lanePaused()) return console.log("STEP 1 SKIP: the lane is already paused");
        console.log("STEP 1: pause the lane");
        bytes memory data = abi.encodeWithSignature("setLanePaused(uint32,bool)", eid, true);
        for (uint256 i = 0; i < pausers.length; i++) {
            uint256 id = vm.snapshotState();
            _simulate(pausers[i], target.oft, data);
            require(_lanePaused(), "simulation: the lane is not paused after setLanePaused");
            vm.revertToState(id);
        }
        _writeFor(pausers, "1-pause-lane", data);
        _simulate(pausers[0], target.oft, data);
    }

    function _blockLibraries() private {
        address blockedLib = _staticAddress(target.oft, abi.encodeWithSignature("BLOCKED_LIB()"));
        if (_blocked(blockedLib)) return console.log("STEP 2 SKIP: both LayerZero libraries are already blocked");
        (address[] memory unpausers, ) = _liveHolders(_roles()[2]);
        address safe;
        for (uint256 i = 0; i < unpausers.length && safe == address(0); i++) {
            if (_isSafe(unpausers[i])) safe = unpausers[i];
        }
        require(safe != address(0), string.concat(target.name, ": no Safe holds UNPAUSER"));
        console.log("STEP 2: block the LayerZero libraries, from the UNPAUSER Safe", safe);
        bytes memory data = abi.encodeWithSignature("blockPathway(uint32)", eid);
        _simulate(safe, target.oft, data);
        require(_blocked(blockedLib), "simulation: the libraries are not blocked after blockPathway");
        _writeSafeFile(_file("2-block-libraries-safe"), safe, target.oft, data);
    }

    /// @dev blockPathway leaves a receive side that is already on BLOCKED_LIB alone, and with it the grace period in
    /// which the endpoint still accepts the previous library. Runs last, on the state after the earlier steps.
    function _endGracePeriod() private {
        address oldLib = _openGracePeriod();
        if (oldLib == address(0)) return;
        address delegate = _staticAddress(target.endpoint, abi.encodeWithSignature("delegates(address)", target.oft));
        bytes memory data =
            abi.encodeCall(IMessageLibManager.setReceiveLibraryTimeout, (target.oft, eid, oldLib, uint256(0)));
        console.log("STEP 2b: end the grace period of the previous receive library", oldLib);
        console.log("  sender, the LayerZero delegate", delegate);
        _simulate(delegate, target.endpoint, data);
        require(_openGracePeriod() == address(0), "simulation: the grace period is still open");
        if (_isSafe(delegate)) return _writeSafeFile(_file("2-end-grace-period-safe"), delegate, target.endpoint, data);
        console.log("  to   ", target.endpoint);
        console.log("  data ", vm.toString(data));
        revert(
            string.concat(
                target.name, ": the previous receive library can still verify. The LayerZero delegate ",
                vm.toString(delegate), " must call setReceiveLibraryTimeout(", vm.toString(target.oft), ", ",
                vm.toString(eid), ", ", vm.toString(oldLib), ", 0) on the endpoint ", vm.toString(target.endpoint)
            )
        );
    }

    /// @dev The library that can still verify next to the current one, or zero. The endpoint counts in blocks.
    function _openGracePeriod() private view returns (address) {
        (address lib, uint256 expiry) =
            ILayerZeroEndpointV2(target.endpoint).receiveLibraryTimeout(target.oft, eid);
        return expiry > block.number ? lib : address(0);
    }

    /// @dev The fallback for a chain without the controls. It stops every lane of the chain.
    function _pauseBridge(address[] memory pausers) private {
        console.log("This OFT has no lane pause. pauseBridge() stops ALL lanes of this chain, not only this one.");
        if (_bridgePaused()) return console.log("FALLBACK SKIP: the whole bridge is already paused");
        bytes memory data = abi.encodeWithSignature("pauseBridge()");
        for (uint256 i = 0; i < pausers.length; i++) {
            if (_isEraVm()) {
                (bool ok, ) = _ethCall(target.name, pausers[i], target.oft, data);
                require(ok, "simulation: pauseBridge reverted");
                console.log("  simulated with eth_call only, so the paused state after it was not read back");
                continue;
            }
            uint256 id = vm.snapshotState();
            _simulate(pausers[i], target.oft, data);
            require(_bridgePaused(), "simulation: the bridge is not paused after pauseBridge");
            vm.revertToState(id);
        }
        console.log("FALLBACK: pause the whole bridge");
        _writeFor(pausers, "1-pause-whole-bridge", data);
    }

    /// @dev Says how native minting stops on a chain that has it, by trying a mint with the bridge paused.
    function _noteNativeMinting(address pauser) private {
        (address[] memory minters, ) = _liveHolders(_roles()[0]);
        if (minters.length == 0) return;
        console.log("NOTE: native minting is on here, minter %s. A lane pause does not stop it.", minters[0]);
        uint256 id = vm.snapshotState();
        if (!_bridgePaused()) _simulate(pauser, target.oft, abi.encodeWithSignature("pauseBridge()"));
        _prankFunded(minters[0]);
        (bool minted, ) = target.oft.call(abi.encodeWithSignature("mint(address,uint256)", minters[0], 1));
        vm.revertToState(id);
        if (minted) {
            console.log("NOTE: pauseBridge() does not stop it on this version either.");
            console.log("NOTE: use pauseContract() on the sync pool's rate limiter instead.");
            return;
        }
        console.log("NOTE: to stop it, a PAUSER sends pauseBridge(), which also stops every lane:");
        console.log("  to   ", target.oft);
        console.log("  data ", vm.toString(abi.encodeWithSignature("pauseBridge()")));
    }

    // ---------------------------------------------------------------------------------------------
    // reads
    // ---------------------------------------------------------------------------------------------

    function _lanePaused() private view returns (bool) {
        return _staticBool(target.oft, abi.encodeWithSignature("isLanePaused(uint32)", eid));
    }

    function _bridgePaused() private view returns (bool) {
        return _staticBool(target.oft, abi.encodeWithSignature("paused()"));
    }

    function _blocked(address blockedLib) private view returns (bool) {
        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(target.endpoint);
        (address receiveLib, bool isDefault) = endpoint.getReceiveLibrary(target.oft, eid);
        return !endpoint.isDefaultSendLibrary(target.oft, eid)
            && endpoint.getSendLibrary(target.oft, eid) == blockedLib && !isDefault && receiveLib == blockedLib;
    }

    function _isSafe(address who) private view returns (bool) {
        (bool ok, bytes memory ret) = _read(who, abi.encodeWithSignature("getThreshold()"));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) != 0;
    }

    function _reportPausers(address[] memory pausers) private {
        uint256 wanted = PAUSE_GAS * WANTED_PAUSES * _gasPrice();
        for (uint256 i = 0; i < pausers.length; i++) {
            if (_isSafe(pausers[i])) {
                console.log("PAUSER Safe", pausers[i]);
                continue;
            }
            uint256 balance = _balance(pausers[i]);
            console.log("PAUSER EOA %s, native balance %s wei", pausers[i], balance);
            string memory warning = _gasWarning(balance, wanted);
            if (bytes(warning).length != 0) console.log(warning);
        }
    }

    function _gasWarning(uint256 balance, uint256 wanted) internal view returns (string memory) {
        if (balance == 0) {
            return string.concat("WARNING: this PAUSER has NO GAS on ", target.name, " and cannot pause. Fund it first.");
        }
        if (balance >= wanted) return "";
        return string.concat(
            "WARNING: this PAUSER is low on gas on ", target.name, ". Ten pauses need about ", vm.toString(wanted), " wei."
        );
    }

    /// @dev Current gas price of the chain, or 0 when the RPC does not give one.
    function _gasPrice() internal virtual returns (uint256 price) {
        (bool ok, bytes memory ret) = _rpc(target.name, "eth_gasPrice", "[]");
        if (ok) return _toUint(ret);
        console.log("NOTE: could not read the gas price, so only an empty PAUSER balance is reported");
    }

    function _balance(address who) private view returns (uint256) {
        if (!_isEraVm()) return who.balance;
        (bool ok, bytes memory ret) =
            _rpc(target.name, "eth_getBalance", string.concat('["', vm.toString(who), '","latest"]'));
        require(ok, "could not read the PAUSER balance");
        return _toUint(ret);
    }

    // ---------------------------------------------------------------------------------------------
    // simulation and files
    // ---------------------------------------------------------------------------------------------

    function _simulate(address from, address to, bytes memory data) private {
        _prankFunded(from);
        (bool ok, bytes memory ret) = to.call(data);
        require(ok, string.concat("simulation from ", vm.toString(from), " reverted: ", vm.toString(ret)));
    }

    /// @dev Prints the call, then writes one Safe file per Safe and one raw transaction file per other sender.
    function _writeFor(address[] memory senders, string memory step, bytes memory data) private {
        console.log("  to   ", target.oft);
        console.log("  data ", vm.toString(data));
        for (uint256 i = 0; i < senders.length; i++) {
            if (_isSafe(senders[i])) {
                _writeSafeFile(_file(string.concat(step, "-safe")), senders[i], target.oft, data);
                continue;
            }
            string memory json = string.concat(
                '{"chainId":"', target.chainId, '","from":"', vm.toString(senders[i]), '","to":"',
                vm.toString(target.oft), '","value":"0","data":"', vm.toString(data), '"}'
            );
            string memory file = _file(string.concat(step, "-eoa"));
            vm.writeJson(json, file);
            console.log("  wrote", file);
        }
    }

    function _outDir() internal view virtual override returns (string memory) {
        return vm.envOr("CUT_OFF_OUT", string("output/cut-off"));
    }

    function _folder() private view returns (string memory) {
        return string.concat(_outDir(), "/", vm.toString(eid));
    }

    function _file(string memory step) private view returns (string memory) {
        return string.concat(_folder(), "/", target.name, "-", step, ".json");
    }

    function _removeFiles() private {
        string[6] memory steps = [
            "1-pause-lane-eoa", "1-pause-lane-safe", "1-pause-whole-bridge-eoa", "1-pause-whole-bridge-safe",
            "2-block-libraries-safe", "2-end-grace-period-safe"
        ];
        for (uint256 i = 0; i < steps.length; i++) _removeFile(_file(steps[i]));
    }
}
