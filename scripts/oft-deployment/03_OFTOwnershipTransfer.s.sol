// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/console.sol";
import "forge-std/Script.sol";

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";

import "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import "@layerzerolabs/lz-evm-oapp-v2/contracts/oapp/utils/RateLimiter.sol";
import "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oapp/interfaces/IOAppOptionsType3.sol";
import "@layerzerolabs/lz-evm-oapp-v2/contracts/oft/interfaces/IOFT.sol";

import "../../contracts/EtherfiOFTUpgradeable.sol";
import {OFTCodeCheck} from "./OFTCodeCheck.sol";

// forge script scripts/oft-deployment/03_OFTOwnershipTransfer.s.sol:OFTOwnershipTransfer --rpc-url "deployment rpc" --sender 0x8D5AAc5d3d5cda4c404fA7ee31B0822B648Bb150 --ledger 
/// Compares every contract it hands over or hands to with a local build first, and checks the controller Safe.
contract OFTOwnershipTransfer is Script, OFTCodeCheck {
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");

    address scriptDeployer;

    function run() public {
        scriptDeployer = DEPLOYER_ADDRESS;
        _requireDeployedCode();
        _requireControllerSafe(DEPLOYMENT_CONTRACT_CONTROLLER);
        vm.startBroadcast();

        EtherfiOFTUpgradeable oft = EtherfiOFTUpgradeable(DEPLOYMENT_OFT);
        ProxyAdmin oftProxyAdmin = ProxyAdmin(DEPLOYMENT_PROXY_ADMIN_CONTRACT);


        // setting the timelock as the LZ delegate so endpoint config (DVNs,
        // message libraries, enforced options) is gated by the timelock delay
        oft.setDelegate(L2_TIMELOCK);

        // granting pauser roles
        oft.setRole(PAUSER_EOA, oft.PAUSER_ROLE(), true);
        oft.setRole(DEPLOYMENT_CONTRACT_CONTROLLER, oft.UNPAUSER_ROLE(), true);
        
        // transfer ownership to the contract controller
        oft.transferOwnership(L2_TIMELOCK);

        // transfer ownership of the proxy admin to the contract controller
        oftProxyAdmin.transferOwnership(L2_TIMELOCK);

        console.log("OFT new owner: %s", oft.owner());
        console.log("OFT proxy admin new owner: %s", oftProxyAdmin.owner());

        vm.stopBroadcast();
    }
}
