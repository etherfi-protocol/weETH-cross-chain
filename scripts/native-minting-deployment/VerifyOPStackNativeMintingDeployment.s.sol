// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Script} from "forge-std/Script.sol";
import "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {console2} from "forge-std/console2.sol";
import "../../contracts/native-minting/DummyTokenUpgradeable.sol";
import "../../contracts/native-minting/EtherfiL2ExchangeRateProvider.sol";
import "../../contracts/native-minting/BucketRateLimiter.sol";
import "../../contracts/native-minting/receivers/L1ScrollReceiverETHUpgradeable.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import "../../contracts/native-minting/EtherfiL1SyncPoolETH.sol";
import "../../contracts/native-minting/l2-syncpools/L2OPStackSyncPoolETHUpgradeable.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import "../../utils/L2Constants.sol";
import "../../utils/LayerZeroHelpers.sol";
import "../ContractCodeChecker.sol";

interface IDelegates {
    function delegates(address oapp) external view returns (address);
}

// Checks the bytecode on Optimism, and the owners and settings on Optimism and Base. Set L1_FORK_RPC, OP_FORK_RPC and
// BASE_FORK_RPC to replace the default RPCs. Bytecode mismatches are printed; a failed owner or setting check reverts.
//
// forge script scripts/native-minting-deployment/VerifyOPStackNativeMintingDeployment.s.sol:VerifyOPStackNativeMintingDeployment --via-ir
contract VerifyOPStackNativeMintingDeployment is Script, L2Constants, ContractCodeChecker, Test {

    bytes32 _ADMIN_SLOT = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
    bytes32 _IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    bytes32 MINTER_ROLE = keccak256("MINTER_ROLE");

    uint256 private failures;

    function readImplAddress(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, _IMPL_SLOT))));
    }

    function run() public {

        //----------------------------------------------------------------------
        // L1 Chain Verification
        //----------------------------------------------------------------------
        vm.createSelectFork(vm.envOr("L1_FORK_RPC", L1_RPC_URL));
        console.log("\n=========== Verifying L1 Contract Bytecode ===========\n");

        {
            console.log("Checking DummyToken contracts...\n");
            address dummyTokenImpl = readImplAddress(OP.L1_DUMMY_TOKEN);
            console.log("DummyToken impl:", dummyTokenImpl);

            bytes memory onchainBytecode = dummyTokenImpl.code;
            bytes memory localBytecode = address(new DummyTokenUpgradeable(18)).code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);

            onchainBytecode = address(new TransparentUpgradeableProxy(dummyTokenImpl, DEPLOYER_ADDRESS, "")).code;
            localBytecode = OP.L1_DUMMY_TOKEN.code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);
        }

        {
            console.log("Checking L1 Receiver contracts...\n");
            address receiverImpl = readImplAddress(OP.L1_RECEIVER);
            console.log("Receiver impl:", receiverImpl);

            bytes memory onchainBytecode = receiverImpl.code;
            bytes memory localBytecode = address(new L1ScrollReceiverETHUpgradeable()).code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);

            onchainBytecode = address(new TransparentUpgradeableProxy(receiverImpl, DEPLOYER_ADDRESS, "")).code;
            localBytecode = OP.L1_RECEIVER.code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);
        }

        _verifyL1(OP);
        _verifyL1(BASE);

        //----------------------------------------------------------------------
        // L2 Chain Verification
        //----------------------------------------------------------------------
        vm.createSelectFork(vm.envOr("OP_FORK_RPC", OP.RPC_URL));
        console.log("\n=========== Verifying L2 Contract Bytecode ===========\n");

        {
            console.log("Checking ExchangeRateProvider contracts...\n");
            address exchangeRateProviderImpl = readImplAddress(OP.L2_EXCHANGE_RATE_PROVIDER);
            console.log("ExchangeRateProvider impl:", exchangeRateProviderImpl);

            bytes memory onchainBytecode = exchangeRateProviderImpl.code;
            bytes memory localBytecode = address(new EtherfiL2ExchangeRateProvider()).code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);

            onchainBytecode = address(new TransparentUpgradeableProxy(exchangeRateProviderImpl, DEPLOYER_ADDRESS, "")).code;
            localBytecode = OP.L2_EXCHANGE_RATE_PROVIDER.code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);
        }

        {
            console.log("Checking BucketRateLimiter contracts...\n");
            address rateLimiterImpl = readImplAddress(OP.L2_SYNC_POOL_RATE_LIMITER);
            console.log("BucketRateLimiter impl:", rateLimiterImpl);

            bytes memory onchainBytecode = rateLimiterImpl.code;
            bytes memory localBytecode = address(new BucketRateLimiter()).code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);

            onchainBytecode = address(new TransparentUpgradeableProxy(rateLimiterImpl, DEPLOYER_ADDRESS, "")).code;
            localBytecode = OP.L2_SYNC_POOL_RATE_LIMITER.code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);
        }

        {
            console.log("Checking L2 SyncPool contracts...\n");
            address syncPoolImpl = readImplAddress(OP.L2_SYNC_POOL);
            console.log("SyncPool impl:", syncPoolImpl);

            bytes memory onchainBytecode = syncPoolImpl.code;
            bytes memory localBytecode = address(new L2OPStackSyncPoolETHUpgradeable(OP.L2_ENDPOINT)).code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);

            onchainBytecode = address(new TransparentUpgradeableProxy(syncPoolImpl, DEPLOYER_ADDRESS, "")).code;
            localBytecode = OP.L2_SYNC_POOL.code;
            verifyContractByteCodeMatchFromByteCode(onchainBytecode, localBytecode);
        }

        _verifyL2(OP);

        vm.createSelectFork(vm.envOr("BASE_FORK_RPC", BASE.RPC_URL));
        _verifyL2(BASE);

        require(failures == 0, string.concat(vm.toString(failures), " native minting checks failed"));
        console.log("All verifications passed for OP and Base");
    }

    function _verifyL1(ConfigPerL2 storage config) internal {
        console.log("\n=========== Verifying L1 configuration for %s ===========\n", config.NAME);

        _checkEq(_proxyAdmin(config.L1_DUMMY_TOKEN), config.L1_DUMMY_TOKEN_PROXY_ADMIN, "dummy token ProxyAdmin");
        _checkEq(_proxyAdmin(config.L1_RECEIVER), config.L1_RECEIVER_PROXY_ADMIN, "receiver ProxyAdmin");
        _checkEq(ProxyAdmin(config.L1_DUMMY_TOKEN_PROXY_ADMIN).owner(), L1_TIMELOCK, "dummy token ProxyAdmin owner");
        _checkEq(ProxyAdmin(config.L1_RECEIVER_PROXY_ADMIN).owner(), L1_TIMELOCK, "receiver ProxyAdmin owner");
        _checkEq(Ownable(config.L1_RECEIVER).owner(), L1_TIMELOCK, "receiver owner");

        DummyTokenUpgradeable dummyToken = DummyTokenUpgradeable(config.L1_DUMMY_TOKEN);
        _check(dummyToken.hasRole(MINTER_ROLE, L1_SYNC_POOL), "L1 sync pool can mint the dummy token");
        _check(!dummyToken.hasRole(0x00, L1_CONTRACT_CONTROLLER), "controller Safe is not a dummy token admin");
        _check(!dummyToken.hasRole(0x00, DEPLOYER_ADDRESS), "deployer is not a dummy token admin");

        EtherfiL1SyncPoolETH pool = EtherfiL1SyncPoolETH(L1_SYNC_POOL);
        _checkEq(pool.getReceiver(config.L2_EID), config.L1_RECEIVER, "L1 sync pool receiver");
        _checkEq(pool.getDummyToken(config.L2_EID), config.L1_DUMMY_TOKEN, "L1 sync pool dummy token");
        _check(pool.peers(config.L2_EID) == LayerZeroHelpers._toBytes32(config.L2_SYNC_POOL), "L1 sync pool peer");
        _checkEq(pool.owner(), L1_TIMELOCK, "L1 sync pool owner");

        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(L1_ENDPOINT);
        _checkEq(IDelegates(L1_ENDPOINT).delegates(L1_SYNC_POOL), L1_TIMELOCK, "L1 sync pool delegate");
        (address receiveLib, bool isDefault) = endpoint.getReceiveLibrary(L1_SYNC_POOL, config.L2_EID);
        _check(receiveLib == L1_RECEIVE_302 && !isDefault, "receive library pinned");
        _checkUln(endpoint.getConfig(L1_SYNC_POOL, L1_RECEIVE_302, config.L2_EID, 2), L1_DVN, "receive DVNs");
    }

    function _verifyL2(ConfigPerL2 storage config) internal {
        console.log("\n=========== Verifying L2 configuration for %s ===========\n", config.NAME);

        L2OPStackSyncPoolETHUpgradeable pool = L2OPStackSyncPoolETHUpgradeable(payable(config.L2_SYNC_POOL));
        _verifyL2Owners(config);

        _checkEq(pool.getL2ExchangeRateProvider(), config.L2_EXCHANGE_RATE_PROVIDER, "pool rate provider");
        _checkEq(pool.getRateLimiter(), config.L2_SYNC_POOL_RATE_LIMITER, "pool rate limiter");
        _checkEq(pool.getTokenOut(), config.L2_OFT, "pool token");
        _checkEq(pool.getMessenger(), config.L2_MESSENGER, "pool messenger");
        _checkEq(pool.getReceiver(), config.L1_RECEIVER, "pool L1 receiver");
        _check(pool.getDstEid() == L1_EID, "pool destination is Ethereum");
        _check(pool.peers(L1_EID) == LayerZeroHelpers._toBytes32(L1_SYNC_POOL), "pool peer");
        _checkEq(pool.getTokenData(ETH_ADDRESS).l1Address, ETH_ADDRESS, "pool accepts ETH");
        _check(pool.getTokenData(ETH_ADDRESS).minSyncAmount > 0, "pool min sync amount");

        BucketRateLimiter limiter = BucketRateLimiter(config.L2_SYNC_POOL_RATE_LIMITER);
        _checkEq(limiter.consumer(), config.L2_SYNC_POOL, "rate limiter consumer");
        (uint64 capacity,,, uint64 refillRate) = limiter.limit();
        _check(capacity == BUCKET_SIZE / 1e12 && refillRate == BUCKET_REFILL_PER_SECOND / 1e12, "rate limit");

        EtherfiL2ExchangeRateProvider provider = EtherfiL2ExchangeRateProvider(config.L2_EXCHANGE_RATE_PROVIDER);
        EtherfiL2ExchangeRateProvider.RateParameters memory params = provider.getRateParameters(ETH_ADDRESS);
        _checkEq(params.rateOracle, config.L2_PRICE_ORACLE, "price oracle");
        _check(params.depositFee >= 0, "deposit fee is not a bonus");
        _check(params.freshPeriod > 0 && params.freshPeriod <= 2 days, "price oracle heartbeat");
        _checkRateBounds(config.L2_EXCHANGE_RATE_PROVIDER);

        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(config.L2_ENDPOINT);
        _checkEq(IDelegates(config.L2_ENDPOINT).delegates(config.L2_SYNC_POOL), L2_TIMELOCK, "pool delegate");
        _checkEq(endpoint.getSendLibrary(config.L2_SYNC_POOL, L1_EID), config.SEND_302, "send library");
        _check(!endpoint.isDefaultSendLibrary(config.L2_SYNC_POOL, L1_EID), "send library pinned");
        _checkUln(endpoint.getConfig(config.L2_SYNC_POOL, config.SEND_302, L1_EID, 2), config.LZ_DVN, "send DVNs");
    }

    function _verifyL2Owners(ConfigPerL2 storage config) private {
        _checkEq(_proxyAdmin(config.L2_SYNC_POOL), config.L2_SYNC_POOL_PROXY_ADMIN, "pool ProxyAdmin");
        _checkEq(
            _proxyAdmin(config.L2_EXCHANGE_RATE_PROVIDER),
            config.L2_EXCHANGE_RATE_PROVIDER_PROXY_ADMIN,
            "rate provider ProxyAdmin"
        );
        _checkEq(ProxyAdmin(config.L2_SYNC_POOL_PROXY_ADMIN).owner(), L2_TIMELOCK, "pool ProxyAdmin owner");
        _checkEq(
            ProxyAdmin(config.L2_EXCHANGE_RATE_PROVIDER_PROXY_ADMIN).owner(),
            L2_TIMELOCK,
            "rate provider ProxyAdmin owner"
        );

        // The Base rate limiter is a UUPS proxy: it has no ProxyAdmin and its owner authorizes upgrades.
        address limiterAdmin = _proxyAdmin(config.L2_SYNC_POOL_RATE_LIMITER);
        _checkEq(limiterAdmin, config.L2_SYNC_POOL_RATE_LIMITER_PROXY_ADMIN, "rate limiter ProxyAdmin");
        if (limiterAdmin != address(0)) {
            _checkEq(ProxyAdmin(limiterAdmin).owner(), L2_TIMELOCK, "rate limiter ProxyAdmin owner");
        }

        _checkEq(Ownable(config.L2_SYNC_POOL).owner(), L2_TIMELOCK, "pool owner");
        _checkEq(Ownable(config.L2_EXCHANGE_RATE_PROVIDER).owner(), L2_TIMELOCK, "rate provider owner");
        _checkEq(Ownable(config.L2_SYNC_POOL_RATE_LIMITER).owner(), L2_TIMELOCK, "rate limiter owner");
    }

    /// @dev A provider that was not upgraded yet has no `getRateBounds`, which counts as a failure.
    function _checkRateBounds(address provider) private {
        (bool ok, bytes memory data) =
            provider.staticcall(abi.encodeCall(EtherfiL2ExchangeRateProvider.getRateBounds, (ETH_ADDRESS)));
        if (!ok || data.length < 64) {
            _check(false, "rate bounds set");
            return;
        }
        (uint256 minRate, uint256 maxRate) = abi.decode(data, (uint256, uint256));
        _check(minRate > 0 && maxRate >= minRate, "rate bounds set");
    }

    function _checkUln(bytes memory config, address[4] memory dvns, string memory label) private {
        bool ok = keccak256(config) == keccak256(LayerZeroHelpers._getExpectedUln4(dvns));
        _check(ok, label);
        if (ok) return;

        UlnConfig memory uln = abi.decode(config, (UlnConfig));
        console.log("       found %s confirmations and these required DVNs:", uln.confirmations);
        for (uint256 i = 0; i < uln.requiredDVNs.length; i++) {
            console.log("      ", uln.requiredDVNs[i]);
        }
    }

    function _checkEq(address actual, address expected, string memory label) private {
        _check(actual == expected, label);
        if (actual != expected) console.log("       expected %s, found %s", expected, actual);
    }

    function _check(bool ok, string memory label) private {
        if (!ok) failures++;
        console.log(ok ? "[PASS]" : "[FAIL]", label);
    }

    function _proxyAdmin(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, _ADMIN_SLOT))));
    }
}
