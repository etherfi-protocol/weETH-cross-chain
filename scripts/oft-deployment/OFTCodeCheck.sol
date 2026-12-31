// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {console} from "forge-std/console.sol";
import {EtherFiTimelock} from "../../contracts/EtherFiTimelock.sol";
import {EtherfiOFTUpgradeable} from "../../contracts/EtherfiOFTUpgradeable.sol";
import {L2Constants} from "../../utils/L2Constants.sol";
import {ContractCodeChecker} from "../ContractCodeChecker.s.sol";
import {ControllerSafeCheck} from "./ControllerSafeCheck.sol";

/**
 * @dev Compares the four contracts of a new chain with local builds. The predicted addresses depend on the
 * deployer and a label, and stay the same when the code changes, so an address alone does not identify the code.
 */
abstract contract OFTCodeCheck is ContractCodeChecker, L2Constants, ControllerSafeCheck {
    bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint256 private localBuilds;

    /// @dev Reverts unless the implementation, proxy, ProxyAdmin and timelock all match and point at each other.
    /// The local builds use CREATE2, because a plain CREATE from a script reverts on Base and OP (see
    /// GnosisHelpers._prankFunded).
    function _requireDeployedCode() internal {
        bytes32 salt = bytes32(++localBuilds);
        console.log("Comparing the OFT implementation with a local build");
        address implementation = address(new EtherfiOFTUpgradeable{salt: salt}(DEPLOYMENT_LZ_ENDPOINT, DEPLOYMENT_BLOCKED_LIB));
        verifyContractByteCodeMatch(DEPLOYMENT_OFT_IMPL, implementation);

        console.log("Comparing the OFT proxy and its ProxyAdmin with a local build");
        bytes memory init =
            abi.encodeCall(EtherfiOFTUpgradeable.initialize, (TOKEN_NAME, TOKEN_SYMBOL, DEPLOYER_ADDRESS));
        address proxy = address(new TransparentUpgradeableProxy{salt: salt}(implementation, DEPLOYER_ADDRESS, init));
        address proxyAdmin = _slotAddress(proxy, ADMIN_SLOT);
        verifyProxyByteCodeMatch(DEPLOYMENT_OFT, proxy, proxyAdmin, DEPLOYMENT_PROXY_ADMIN_CONTRACT);
        verifyFullMatch(DEPLOYMENT_PROXY_ADMIN_CONTRACT, proxyAdmin);
        require(_slotAddress(DEPLOYMENT_OFT, IMPLEMENTATION_SLOT) == DEPLOYMENT_OFT_IMPL, "implementation slot mismatch");
        require(_slotAddress(DEPLOYMENT_OFT, ADMIN_SLOT) == DEPLOYMENT_PROXY_ADMIN_CONTRACT, "admin slot mismatch");

        console.log("Comparing the timelock with a local build");
        address[] memory controller = new address[](1);
        controller[0] = DEPLOYMENT_CONTRACT_CONTROLLER;
        verifyFullMatch(L2_TIMELOCK, address(new EtherFiTimelock{salt: salt}(3 days, controller, controller, address(0))));
    }
}
