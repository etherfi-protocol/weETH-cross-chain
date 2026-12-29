// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import "forge-std/console.sol";
import "forge-std/Script.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "../../contracts/native-minting/receivers/L1ScrollReceiverETHUpgradeable.sol";
import "../../contracts/native-minting/DummyTokenUpgradeable.sol";
import "../../utils/GnosisHelpers.sol";
import "../../utils/L2Constants.sol";
import "../../utils/LayerZeroHelpers.sol";
import "../../interfaces/ICreate3Deployer.sol";
import "../../contracts/native-minting/EtherfiL1SyncPoolETH.sol";
import "../../contracts/libraries/Constants.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// forge script scripts/native-minting-deployment/DeployConfigureL1OPStack.s.sol:DeployConfigureL1OPStack --evm-version "shanghai" --via-ir
contract DeployConfigureL1OPStack is Script, L2Constants, GnosisHelpers {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;

    ICreate3Deployer private CREATE3 = ICreate3Deployer(L2_CREATE3_DEPLOYER);

    function getTargetChain() internal view returns (ConfigPerL2 storage) {
        string memory chain = vm.envString("TARGET_CHAIN");
        bytes32 chainHash = keccak256(bytes(chain));

        if (chainHash == keccak256("op")) return OP;
        if (chainHash == keccak256("scroll")) return SCROLL;
        if (chainHash == keccak256("ink")) return INK;

        revert("DeployConfigureL1OPStack: unknown TARGET_CHAIN");
    }

    function getSalt(ConfigPerL2 storage config, string memory label) internal view returns (bytes32) {
        return keccak256(bytes(string.concat(config.NAME, label)));
    }

    function deployDummyToken(ConfigPerL2 storage config) internal returns (address) {
        address impl = CREATE3.deployCreate3(
            getSalt(config, "DummyTokenImpl"),
            abi.encodePacked(type(DummyTokenUpgradeable).creationCode, abi.encode(uint8(18)))
        );

        string memory tokenName = string.concat(config.NAME, " Dummy ETH");
        string memory tokenSymbol = string.concat(config.NAME, "ETH");

        bytes memory proxyCreationCode = abi.encodePacked(
            type(TransparentUpgradeableProxy).creationCode,
            abi.encode(
                impl,
                L1_TIMELOCK,
                abi.encodeWithSelector(DummyTokenUpgradeable.initialize.selector, tokenName, tokenSymbol, DEPLOYER_ADDRESS)
            )
        );
        address proxy = CREATE3.deployCreate3(getSalt(config, "DummyToken"), proxyCreationCode);
        console.log("DummyToken deployed at:", proxy);
        require(proxy == config.L1_DUMMY_TOKEN, "Dummy Token address mismatch");

        DummyTokenUpgradeable dummyToken = DummyTokenUpgradeable(proxy);
        dummyToken.grantRole(MINTER_ROLE, L1_SYNC_POOL);
        dummyToken.grantRole(DEFAULT_ADMIN_ROLE, L1_TIMELOCK);
        dummyToken.renounceRole(DEFAULT_ADMIN_ROLE, DEPLOYER_ADDRESS);

        return proxy;
    }

    function deployReceiver(ConfigPerL2 storage config) internal returns (address) {
        address impl = CREATE3.deployCreate3(
            getSalt(config, "ReceiverImpl"),
            type(L1ScrollReceiverETHUpgradeable).creationCode
        );

        bytes memory proxyCreationCode = abi.encodePacked(
            type(TransparentUpgradeableProxy).creationCode,
            abi.encode(
                impl,
                L1_TIMELOCK,
                abi.encodeWithSelector(
                    L1ScrollReceiverETHUpgradeable.initialize.selector,
                    L1_SYNC_POOL,
                    config.L1_MESSENGER,
                    L1_TIMELOCK
                )
            )
        );
        address proxy = CREATE3.deployCreate3(getSalt(config, "Receiver"), proxyCreationCode);
        console.log("Receiver deployed at:", proxy);
        require(proxy == config.L1_RECEIVER, "Receiver address mismatch");

        return proxy;
    }

    /// @dev Calls for the L1 timelock, in execution order. The libraries and DVNs are set before `setPeer`, so the
    ///      lane never accepts messages under the endpoint defaults.
    function getTimelockCalls(ConfigPerL2 storage config)
        internal
        view
        returns (address[] memory targets, bytes[] memory payloads)
    {
        targets = new address[](6);
        payloads = new bytes[](6);

        targets[0] = L1_VAMP;
        payloads[0] = abi.encodeWithSignature(
            "registerToken(address,address,bool,uint16,uint32,uint32,bool)",
            config.L1_DUMMY_TOKEN, address(0), true, 0, 20_000, 2_000_000, true
        );

        targets[1] = L1_SYNC_POOL;
        payloads[1] = abi.encodeWithSignature("setReceiver(uint32,address)", config.L2_EID, config.L1_RECEIVER);

        targets[2] = L1_SYNC_POOL;
        payloads[2] = abi.encodeWithSignature("setDummyToken(uint32,address)", config.L2_EID, config.L1_DUMMY_TOKEN);

        targets[3] = L1_ENDPOINT;
        payloads[3] =
            abi.encodeCall(IMessageLibManager.setReceiveLibrary, (L1_SYNC_POOL, config.L2_EID, L1_RECEIVE_302, 0));

        targets[4] = L1_ENDPOINT;
        payloads[4] = abi.encodeCall(
            IMessageLibManager.setConfig,
            (L1_SYNC_POOL, L1_RECEIVE_302, LayerZeroHelpers.getDVNConfig(config.L2_EID, L1_DVN))
        );

        targets[5] = L1_SYNC_POOL;
        payloads[5] = abi.encodeWithSignature(
            "setPeer(uint32,bytes32)", config.L2_EID, LayerZeroHelpers._toBytes32(config.L2_SYNC_POOL)
        );
    }

    function getTimelockTransactions(ConfigPerL2 storage config)
        internal
        view
        returns (string memory scheduleTxs, string memory executeTxs)
    {
        (address[] memory targets, bytes[] memory payloads) = getTimelockCalls(config);
        scheduleTxs = _getGnosisHeader("1", L1_TIMELOCK_GNOSIS);
        executeTxs = scheduleTxs;

        for (uint256 i = 0; i < targets.length; i++) {
            bool isLast = i == targets.length - 1;
            scheduleTxs = string.concat(scheduleTxs, _getGnosisScheduleTransaction(targets[i], payloads[i], isLast));
            executeTxs = string.concat(executeTxs, _getGnosisExecuteTransaction(targets[i], payloads[i], isLast));
        }
    }

    function run() public {
        ConfigPerL2 storage config = getTargetChain();
        console.log("Target chain:", config.NAME);

        vm.startBroadcast(DEPLOYER_ADDRESS);

        console.log("Deploying L1 contracts for", config.NAME);
        deployDummyToken(config);
        deployReceiver(config);

        vm.createDir("./output", true);

        string memory schedulePath = string.concat("./output/", config.NAME, "_L1_TimelockSchedule.json");
        string memory executePath = string.concat("./output/", config.NAME, "_L1_TimelockExecute.json");

        (string memory scheduleTxs, string memory executeTxs) = getTimelockTransactions(config);
        vm.writeJson(scheduleTxs, schedulePath);
        vm.writeJson(executeTxs, executePath);

        vm.stopBroadcast();

        console.log("Simulating gnosis transaction bundles...");
        executeGnosisTransactionBundle(schedulePath, L1_TIMELOCK_GNOSIS);
        vm.warp(block.timestamp + L1_TIMELOCK_DELAY);
        executeGnosisTransactionBundle(executePath, L1_TIMELOCK_GNOSIS);
        console.log("All transaction bundles simulated successfully");

    }
}
