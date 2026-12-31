// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import "forge-std/console.sol";
import "forge-std/Script.sol";

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import "@layerzerolabs/lz-evm-oapp-v2/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import { OptionsBuilder } from "@layerzerolabs/lz-evm-oapp-v2/contracts/oapp/libs/OptionsBuilder.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "../../contracts/native-minting/EtherfiL2ExchangeRateProvider.sol";
import "../../contracts/native-minting/l2-syncpools/L2OPStackSyncPoolETHUpgradeable.sol";
import "../../contracts/native-minting/BucketRateLimiter.sol";
import "../../contracts/libraries/Constants.sol";
import "../../contracts/EtherfiOFTUpgradeable.sol";

import "../../utils/L2Constants.sol";
import "../../utils/LayerZeroHelpers.sol";
import "../../utils/GnosisHelpers.sol";
import "../../interfaces/ICreate3Deployer.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";

// forge script scripts/native-minting-deployment/DeployConfigureL2OPStack.s.sol:DeployConfigureL2OPStack --evm-version "shanghai" --via-ir
contract DeployConfigureL2OPStack is Script, L2Constants, GnosisHelpers {
    using OptionsBuilder for bytes;

    uint256 public constant MIN_SYNC_AMOUNT = 0.01 ether;

    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    uint256 private localBuilds;

    ICreate3Deployer private CREATE3 = ICreate3Deployer(L2_CREATE3_DEPLOYER);

    function getTargetChain() internal view returns (ConfigPerL2 storage) {
        string memory chain = _targetChain();
        bytes32 chainHash = keccak256(bytes(chain));


        if (chainHash == keccak256("op")) return OP;
        if (chainHash == keccak256("scroll")) return SCROLL;
        if (chainHash == keccak256("ink")) return INK;

        revert("DeployConfigureL2OPStack: unknown TARGET_CHAIN");
    }

    function getSalt(string memory label) internal pure returns (bytes32) {
        return keccak256(bytes(label));
    }

    /// @dev No default: the bounds must sit close to the live rate, so the operator passes them per deployment.
    function _rateBounds() internal view virtual returns (uint128 minRate, uint128 maxRate) {
        return (SafeCast.toUint128(vm.envUint("MIN_RATE")), SafeCast.toUint128(vm.envUint("MAX_RATE")));
    }

    function deployExchangeRateProvider(ConfigPerL2 storage config) internal returns (address) {
        address impl = CREATE3.deployCreate3(
            getSalt("ExchangeRateProviderImpl"),
            type(EtherfiL2ExchangeRateProvider).creationCode
        );

        bytes memory proxyCreationCode = abi.encodePacked(
            type(TransparentUpgradeableProxy).creationCode,
            abi.encode(
                impl,
                L2_TIMELOCK,
                abi.encodeWithSelector(EtherfiL2ExchangeRateProvider.initialize.selector, DEPLOYER_ADDRESS)
            )
        );
        address proxy = CREATE3.deployCreate3(getSalt("ExchangeRateProvider"), proxyCreationCode);
        console.log("ExchangeRateProvider deployed at:", proxy);
        require(proxy == config.L2_EXCHANGE_RATE_PROVIDER, "ExchangeRateProvider address mismatch");

        EtherfiL2ExchangeRateProvider provider = EtherfiL2ExchangeRateProvider(proxy);
        provider.setRateParameters(Constants.ETH_ADDRESS, config.L2_PRICE_ORACLE, 0, L2_PRICE_ORACLE_HEART_BEAT);
        (uint128 minRate, uint128 maxRate) = _rateBounds();
        provider.setRateBounds(Constants.ETH_ADDRESS, minRate, maxRate);
        provider.transferOwnership(L2_TIMELOCK);

        return proxy;
    }

    function deployBucketRateLimiter(ConfigPerL2 storage config) internal returns (address) {
        address impl = CREATE3.deployCreate3(
            getSalt("BucketRateLimiterImpl"),
            type(BucketRateLimiter).creationCode
        );

        bytes memory proxyCreationCode = abi.encodePacked(
            type(TransparentUpgradeableProxy).creationCode,
            abi.encode(
                impl,
                L2_TIMELOCK,
                abi.encodeWithSelector(BucketRateLimiter.initialize.selector, DEPLOYER_ADDRESS)
            )
        );
        address proxy = CREATE3.deployCreate3(getSalt("BucketRateLimiter"), proxyCreationCode);
        console.log("BucketRateLimiter deployed at:", proxy);
        require(proxy == config.L2_SYNC_POOL_RATE_LIMITER, "BucketRateLimiter address mismatch");

        BucketRateLimiter limiter = BucketRateLimiter(proxy);
        limiter.setCapacity(BUCKET_SIZE);
        limiter.setRefillRatePerSecond(BUCKET_REFILL_PER_SECOND);
        limiter.updateConsumer(config.L2_SYNC_POOL);
        limiter.transferOwnership(L2_TIMELOCK);

        return proxy;
    }

    function deploySyncPool(
        ConfigPerL2 storage config,
        address exchangeRateProvider,
        address bucketRateLimiter
    ) internal returns (address) {
        address impl = CREATE3.deployCreate3(
            getSalt("L2SyncPoolImpl"),
            abi.encodePacked(type(L2OPStackSyncPoolETHUpgradeable).creationCode, abi.encode(config.L2_ENDPOINT))
        );

        bytes memory proxyCreationCode = abi.encodePacked(
            type(TransparentUpgradeableProxy).creationCode,
            abi.encode(
                impl,
                L2_TIMELOCK,
                abi.encodeWithSelector(
                    L2OPStackSyncPoolETHUpgradeable.initialize.selector,
                    exchangeRateProvider,
                    bucketRateLimiter,
                    config.L2_OFT,
                    L1_EID,
                    config.L2_MESSENGER,
                    config.L1_RECEIVER,
                    DEPLOYER_ADDRESS
                )
            )
        );
        address proxy = CREATE3.deployCreate3(getSalt("L2SyncPool"), proxyCreationCode);
        console.log("L2SyncPool deployed at:", proxy);
        require(proxy == config.L2_SYNC_POOL, "L2SyncPool address mismatch");

        L2OPStackSyncPoolETHUpgradeable syncPool = L2OPStackSyncPoolETHUpgradeable(proxy);

        syncPool.setPeer(L1_EID, LayerZeroHelpers._toBytes32(L1_SYNC_POOL));
        IOAppOptionsType3(proxy).setEnforcedOptions(getEnforcedOptions(L1_EID));
        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(config.L2_ENDPOINT);
        endpoint.setSendLibrary(proxy, L1_EID, config.SEND_302);
        endpoint.setConfig(proxy, config.SEND_302, LayerZeroHelpers.getDVNConfig(L1_EID, config.LZ_DVN));

        syncPool.setL1TokenIn(Constants.ETH_ADDRESS, Constants.ETH_ADDRESS);
        syncPool.setMinSyncAmount(Constants.ETH_ADDRESS, MIN_SYNC_AMOUNT);

        // The delegate can change the DVNs and the libraries, so it moves with the ownership.
        syncPool.setDelegate(L2_TIMELOCK);
        syncPool.transferOwnership(L2_TIMELOCK);

        return proxy;
    }

    function getEnforcedOptions(uint32 _eid) internal pure returns (EnforcedOptionParam[] memory) {
        EnforcedOptionParam[] memory enforcedOptions = new EnforcedOptionParam[](3);
        enforcedOptions[0] = EnforcedOptionParam({
            eid: _eid,
            msgType: 0,
            options: OptionsBuilder.newOptions().addExecutorLzReceiveOption(400_000, 0)
        });
        enforcedOptions[1] = EnforcedOptionParam({
            eid: _eid,
            msgType: 1,
            options: OptionsBuilder.newOptions().addExecutorLzReceiveOption(400_000, 0)
        });
        enforcedOptions[2] = EnforcedOptionParam({
            eid: _eid,
            msgType: 2,
            options: OptionsBuilder.newOptions().addExecutorLzReceiveOption(400_000, 0)
        });
        return enforcedOptions;
    }

    /// @dev The OFT is owned by the timelock, so the Safe schedules the grant and executes it after the delay.
    function getGrantMinterTransactions(ConfigPerL2 storage config, address safe)
        internal
        view
        returns (string memory scheduleTxs, string memory executeTxs)
    {
        bytes memory grantMinterData = _grantMinterCalldata(config);
        string memory header = _getGnosisHeader(config.CHAIN_ID, safe);

        scheduleTxs =
            string.concat(header, _getGnosisScheduleTransaction(L2_TIMELOCK, config.L2_OFT, grantMinterData, true));
        executeTxs =
            string.concat(header, _getGnosisExecuteTransaction(L2_TIMELOCK, config.L2_OFT, grantMinterData, true));
    }

    /// @dev The Safe that can both schedule and execute on the live timelock. L2Constants still names the earlier
    /// Safe on some chains, so the roles decide.
    function _timelockSafe(ConfigPerL2 storage config) internal view returns (address) {
        address[2] memory candidates = [DEPLOYMENT_CONTRACT_CONTROLLER, config.L2_CONTRACT_CONTROLLER_SAFE];
        IAccessControl timelock = IAccessControl(L2_TIMELOCK);
        for (uint256 i = 0; i < candidates.length; i++) {
            bool proposer = timelock.hasRole(keccak256("PROPOSER_ROLE"), candidates[i]);
            if (proposer && timelock.hasRole(keccak256("EXECUTOR_ROLE"), candidates[i])) return candidates[i];
        }
        revert("no known Safe is both proposer and executor on the timelock");
    }

    /// @dev Checks a sync pool that is already at its address before a batch gives it the minter role.
    function _requireExpectedSyncPool(ConfigPerL2 storage config) internal {
        address pool = config.L2_SYNC_POOL;
        address implementation = address(uint160(uint256(vm.load(pool, IMPLEMENTATION_SLOT))));
        // CREATE2, because a plain CREATE from a script reverts on Base and OP (see GnosisHelpers._prankFunded)
        address local = address(new L2OPStackSyncPoolETHUpgradeable{salt: bytes32(++localBuilds)}(config.L2_ENDPOINT));
        require(
            implementation.codehash == local.codehash,
            "existing sync pool code differs from the local build"
        );
        address proxyAdmin = address(uint160(uint256(vm.load(pool, ADMIN_SLOT))));
        require(ProxyAdmin(proxyAdmin).owner() == L2_TIMELOCK, "existing sync pool ProxyAdmin is not the timelock's");

        L2OPStackSyncPoolETHUpgradeable syncPool = L2OPStackSyncPoolETHUpgradeable(payable(pool));
        require(syncPool.owner() == L2_TIMELOCK, "existing sync pool is not owned by the timelock");
        require(syncPool.peers(L1_EID) == LayerZeroHelpers._toBytes32(L1_SYNC_POOL), "existing sync pool has another peer");
        require(
            syncPool.getL2ExchangeRateProvider() == config.L2_EXCHANGE_RATE_PROVIDER
                && syncPool.getRateLimiter() == config.L2_SYNC_POOL_RATE_LIMITER
                && syncPool.getTokenOut() == config.L2_OFT,
            "existing sync pool is wired to other contracts"
        );
    }

    /// @dev Older OFTs use OpenZeppelin AccessControl; newer ones use Solady EnumerableRoles, where MINTER_ROLE is 1.
    function _grantMinterCalldata(ConfigPerL2 storage config) internal view returns (bytes memory) {
        uint256 minterRole = EtherfiOFTUpgradeable(config.L2_OFT).MINTER_ROLE();
        if (minterRole == 1) {
            return abi.encodeWithSignature("setRole(address,uint256,bool)", config.L2_SYNC_POOL, minterRole, true);
        }
        return abi.encodeWithSignature("grantRole(bytes32,address)", bytes32(minterRole), config.L2_SYNC_POOL);
    }

    function testDepositAndSync(ConfigPerL2 storage config) internal {
        console.log("--- Testing deposit and sync flow ---");

        L2OPStackSyncPoolETHUpgradeable syncPool = L2OPStackSyncPoolETHUpgradeable(payable(config.L2_SYNC_POOL));

        // Warp forward so the bucket rate limiter refills after fresh deployment
        vm.warp(block.timestamp + 1 hours);

        address testUser = address(0xBEEF);
        uint256 depositAmount = 0.1 ether;
        vm.deal(testUser, 10 ether);
        vm.startPrank(testUser);

        uint256 amountOut = syncPool.deposit{value: depositAmount}(Constants.ETH_ADDRESS, depositAmount, 0);
        console.log("Deposited ETH:", depositAmount);
        console.log("Received weETH:", amountOut);
        require(amountOut > 0, "No weETH minted");

        MessagingFee memory fee = syncPool.quoteSync(Constants.ETH_ADDRESS, "", false);
        console.log("Sync LZ fee:", fee.nativeFee);

        (uint256 unsyncedIn, uint256 unsyncedOut) = syncPool.sync{value: fee.nativeFee}(
            Constants.ETH_ADDRESS, "", fee
        );
        console.log("Synced amountIn:", unsyncedIn);
        console.log("Synced amountOut:", unsyncedOut);

        vm.stopPrank();
        console.log("--- Deposit and sync test passed ---");
    }

    function run() public {
        ConfigPerL2 storage config = getTargetChain();
        console.log("Target chain:", config.NAME);

        if (config.L2_SYNC_POOL.code.length == 0) {
            vm.startBroadcast(DEPLOYER_ADDRESS);
            address provider = deployExchangeRateProvider(config);
            address limiter = deployBucketRateLimiter(config);
            deploySyncPool(config, provider, limiter);
            vm.stopBroadcast();
        }
        _requireExpectedSyncPool(config);
        address safe = _timelockSafe(config);
        console.log("Timelock Safe:", safe);

        vm.createDir("./output", true);

        string memory schedulePath = string.concat("./output/", config.NAME, "_L2_GrantMinter_Schedule.json");
        string memory executePath = string.concat("./output/", config.NAME, "_L2_GrantMinter_Execute.json");

        (string memory scheduleTxs, string memory executeTxs) = getGrantMinterTransactions(config, safe);
        vm.writeJson(scheduleTxs, schedulePath);
        vm.writeJson(executeTxs, executePath);

        console.log("Simulating gnosis transaction bundles...");
        executeGnosisTransactionBundle(schedulePath, safe);
        uint256 scheduledAt = block.timestamp;
        vm.warp(scheduledAt + L2_TIMELOCK_DELAY);
        executeGnosisTransactionBundle(executePath, safe);
        // Go back in time so the forked price feed is still fresh for the deposit below.
        vm.warp(scheduledAt);
        console.log("All transaction bundles simulated successfully");

        testDepositAndSync(config);
    }
}
