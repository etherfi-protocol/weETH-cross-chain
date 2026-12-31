// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {ControlsBase, console} from "./ControlsBase.sol";

interface ICreateX {
    function deployCreate2(bytes32 salt, bytes memory initCode) external payable returns (address);
    function computeCreate2Address(bytes32 guardedSalt, bytes32 initCodeHash) external view returns (address);
}

/**
 * @notice Deploys the OFT controls implementation for one chain with CREATE2 through the CreateX factory. The
 * address depends on the code, and the code holds the chain's LayerZero endpoint and BlockedMessageLib, so chains
 * with the same two values share an address and the others differ.
 *
 *   TARGET_CHAIN=base forge script scripts/oft-controls/DeployImpl.s.sol --rpc-url <rpc> --broadcast
 *
 * Reads the endpoint and BLOCKED_LIB from registry/chains.json. `ethereum` deploys the adapter, every other chain the L2 token.
 * Run without --broadcast to print the address it would deploy to. Safe to run twice: it skips a chain whose
 * implementation already exists. Both paths compare the code hash with a local build.
 */
contract DeployImpl is ControlsBase {
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);
    bytes32 internal constant SALT = keccak256("weETH-oft-controls-implementation-v1");

    function run() external returns (address impl) {
        return deploy(vm.envString("TARGET_CHAIN"));
    }

    function deploy(string memory chain) public returns (address impl) {
        _load(chain);
        bytes memory initCode = _implInitCode();
        // CreateX hashes a salt that is neither zero-prefixed nor sender-prefixed, so the address ignores the sender.
        impl = CREATEX.computeCreate2Address(keccak256(abi.encode(SALT)), keccak256(initCode));
        console.log("chain", chain);
        console.log("endpoint", target.endpoint);
        console.log("blocked lib", target.blockedLib);
        console.log("implementation", impl);

        if (impl.code.length != 0) {
            console.log("already deployed, skipping");
        } else {
            vm.startBroadcast();
            address deployed = CREATEX.deployCreate2(SALT, initCode);
            vm.stopBroadcast();
            require(deployed == impl, "deployed address differs from the predicted one");
        }
        _check(impl);
    }

    /// @dev The code hash covers the code and its constructor values. The rest checks those values against the
    /// chain: the blocked library must be the one the endpoint created and registered in its own constructor.
    function _check(address impl) internal {
        require(impl.codehash == _expectedCodehash(), "implementation code differs from the local build");
        require(
            _staticAddress(target.endpoint, abi.encodeWithSignature("blockedLibrary()")) == target.blockedLib,
            "BLOCKED_LIB is not the endpoint's blockedLibrary"
        );
        require(
            _staticAddress(target.oft, abi.encodeWithSignature("endpoint()")) == target.endpoint,
            "registry endpoint differs from the live OFT"
        );
        (bool ok, bytes memory ret) = impl.staticcall(abi.encodeWithSignature("decimalConversionRate()"));
        require(ok && abi.decode(ret, (uint256)) == 1e12, "unexpected decimal conversion rate");
        console.log("code hash matches the local build");
        console.log("implementation checks passed");
    }
}
