// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ChainFork} from "./base/ChainFork.sol";

import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import "../scripts/native-minting-deployment/DeployConfigureL1OPStack.s.sol";
import "../scripts/native-minting-deployment/DeployConfigureL2OPStack.s.sol";

interface ICreateX {
    function computeCreate3Address(bytes32 salt) external view returns (address);
}

interface IDelegates {
    function delegates(address oapp) external view returns (address);
}

/// @dev Ink has no native-minting addresses in `L2Constants`, so the harnesses fill in the CREATE3 ones.
abstract contract InkTarget is L2Constants {
    ICreateX private constant CREATEX = ICreateX(L2_CREATE3_DEPLOYER);

    function _targetChain() internal pure virtual override returns (string memory) {
        return "ink";
    }

    function predict(string memory label) public view returns (address) {
        return CREATEX.computeCreate3Address(keccak256(abi.encode(keccak256(bytes(label)))));
    }
}

contract L2Harness is DeployConfigureL2OPStack, InkTarget {
    /// @param name Prefix of the files the script writes, one per test because tests run in parallel
    constructor(string memory name) {
        INK.NAME = name;
        INK.L2_SYNC_POOL = predict("L2SyncPool");
        INK.L2_SYNC_POOL_RATE_LIMITER = predict("BucketRateLimiter");
        INK.L2_EXCHANGE_RATE_PROVIDER = predict("ExchangeRateProvider");
        INK.L1_RECEIVER = address(0xBEEF01);
    }

    function _rateBounds() internal pure override returns (uint128 minRate, uint128 maxRate) {
        return (1 ether, 1.5 ether);
    }

    function _targetChain() internal pure override(L2Constants, InkTarget) returns (string memory) {
        return InkTarget._targetChain();
    }

    function ink() external view returns (ConfigPerL2 memory) {
        return INK;
    }

    function requireExpectedSyncPool() external {
        _requireExpectedSyncPool(INK);
    }
}

/// @dev Builds the minter grant for a chain whose sync pool is live.
contract GrantHarness is DeployConfigureL2OPStack {
    function _targetChain() internal pure override returns (string memory) {
        return "op";
    }

    function op() external view returns (ConfigPerL2 memory) {
        return OP;
    }

    function timelockSafe() external view returns (address) {
        return _timelockSafe(OP);
    }

    function writeBatches() external view returns (string memory scheduleTxs, string memory executeTxs) {
        return getGrantMinterTransactions(OP, _timelockSafe(OP));
    }
}

contract L1Harness is DeployConfigureL1OPStack, InkTarget {
    constructor(address l2SyncPool) {
        INK.NAME = "test-ink";
        INK.L1_DUMMY_TOKEN = predict("test-inkDummyToken");
        INK.L1_RECEIVER = predict("test-inkReceiver");
        INK.L2_SYNC_POOL = l2SyncPool;
    }

    function _targetChain() internal pure override(L2Constants, InkTarget) returns (string memory) {
        return InkTarget._targetChain();
    }

    function ink() external view returns (ConfigPerL2 memory) {
        return INK;
    }
}

/**
 * @dev Runs the deployment scripts for a chain that has no native minting yet and checks who controls the result.
 * Reads WEETH_RPC_<chain>, or the registry RPC.
 */
contract NativeMintingDeployTest is ChainFork {
    address constant L1_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address constant L2_TIMELOCK = 0x851Dd540f4D2Ec78120De0a0cc87B21EdE5Df5C6;
    address constant L1_SYNC_POOL = 0xD789870beA40D056A4d26055d0bEFcC8755DA146;
    address constant CONTROLLER = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
    address constant DEPLOYER = 0x8D5AAc5d3d5cda4c404fA7ee31B0822B648Bb150;
    uint32 constant L1_EID = 30101;
    uint32 constant ULN_CONFIG = 2;
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function test_l2_contracts_belong_to_the_timelock() public {
        _fork("ink");
        vm.deal(DEPLOYER, 1 ether);

        L2Harness script = _inkScript("test-ink-owners");
        _run(script);
        ConfigPerL2 memory c = script.ink();

        _assertControlledBy(c.L2_SYNC_POOL, L2_TIMELOCK);
        _assertControlledBy(c.L2_EXCHANGE_RATE_PROVIDER, L2_TIMELOCK);
        _assertControlledBy(c.L2_SYNC_POOL_RATE_LIMITER, L2_TIMELOCK);
        assertEq(IDelegates(c.L2_ENDPOINT).delegates(c.L2_SYNC_POOL), L2_TIMELOCK, "pool delegate");
        assertEq(
            L2OPStackSyncPoolETHUpgradeable(payable(c.L2_SYNC_POOL)).getTokenData(Constants.ETH_ADDRESS).minSyncAmount,
            0.01 ether,
            "min sync amount"
        );

        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(c.L2_ENDPOINT);
        assertFalse(endpoint.isDefaultSendLibrary(c.L2_SYNC_POOL, L1_EID), "send library not pinned");
        _assertFourDvns(endpoint.getConfig(c.L2_SYNC_POOL, c.SEND_302, L1_EID, ULN_CONFIG), c.LZ_DVN);
    }

    /// @dev A second run finds the pool at its address. It may only write a grant for the pool this repo builds.
    function test_a_sync_pool_with_other_code_gets_no_minter_grant() public {
        _fork("ink");
        vm.deal(DEPLOYER, 1 ether);
        L2Harness script = _inkScript("test-ink-code");
        _run(script);
        script.requireExpectedSyncPool();

        bytes32 implementationSlot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        address pool = script.ink().L2_SYNC_POOL;
        address implementation = address(uint160(uint256(vm.load(pool, implementationSlot))));
        vm.etch(implementation, abi.encodePacked(implementation.code, hex"00"));
        vm.expectRevert("existing sync pool code differs from the local build");
        script.run();
    }

    /// @dev L2Constants names an earlier Safe for OP. The batches must come from the one the timelock accepts.
    function test_op_grant_comes_from_the_safe_that_controls_the_timelock() public {
        _fork("op");
        GrantHarness script = new GrantHarness();
        address safe = script.timelockSafe();
        assertEq(safe, 0x7a00657a45420044bc526B90Ad667aFfaee0A868, "Safe");
        assertTrue(safe != script.op().L2_CONTRACT_CONTROLLER_SAFE, "the constant already names this Safe");

        (string memory scheduleTxs, string memory executeTxs) = script.writeBatches();
        assertEq(vm.parseJsonAddress(scheduleTxs, ".safeAddress"), safe, "schedule Safe");
        assertEq(vm.parseJsonAddress(executeTxs, ".safeAddress"), safe, "execute Safe");
        vm.prank(safe);
        (bool ok,) = L2_TIMELOCK.call(vm.parseJsonBytes(scheduleTxs, ".transactions[0].data"));
        assertTrue(ok, "schedule");
        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        (ok,) = L2_TIMELOCK.call(vm.parseJsonBytes(executeTxs, ".transactions[0].data"));
        assertTrue(ok, "execute");
    }

    function test_l1_contracts_belong_to_the_timelock() public {
        _fork("ethereum");
        vm.deal(DEPLOYER, 1 ether);

        L1Harness script = new L1Harness(address(0xBEEF02));
        script.run();
        _removeOutput("test-ink_L1_TimelockSchedule.json");
        _removeOutput("test-ink_L1_TimelockExecute.json");
        ConfigPerL2 memory c = script.ink();

        _assertControlledBy(c.L1_RECEIVER, L1_TIMELOCK);
        assertEq(_proxyAdminOwner(c.L1_DUMMY_TOKEN), L1_TIMELOCK, "dummy token ProxyAdmin owner");

        DummyTokenUpgradeable dummy = DummyTokenUpgradeable(c.L1_DUMMY_TOKEN);
        assertTrue(dummy.hasRole(0x00, L1_TIMELOCK), "timelock is not the dummy token admin");
        assertFalse(dummy.hasRole(0x00, CONTROLLER), "controller Safe can grant dummy token roles");
        assertFalse(dummy.hasRole(0x00, DEPLOYER), "deployer can grant dummy token roles");

        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(0x1a44076050125825900e736c501f859c50fE728c);
        address receiveLib = 0xc02Ab410f0734EFa3F14628780e6e695156024C2;
        (address lib, bool isDefault) = endpoint.getReceiveLibrary(L1_SYNC_POOL, c.L2_EID);
        assertEq(lib, receiveLib, "receive library");
        assertFalse(isDefault, "receive library not pinned");
        _assertFourDvns(
            endpoint.getConfig(L1_SYNC_POOL, receiveLib, c.L2_EID, ULN_CONFIG),
            [
                0x06559EE34D85a88317Bf0bfE307444116c631b67,
                0x380275805876Ff19055EA900CDb2B46a94ecF20D,
                0x589dEDbD617e0CBcB916A9223F4d1300c294236b,
                0xa59BA433ac34D2927232918Ef5B2eaAfcF130BA5
            ]
        );
    }

    function _inkScript(string memory name) internal returns (L2Harness script) {
        script = new L2Harness(name);
        // The Ink weETH/eETH feed has not updated since June 2026, so the provider rejects its live answer.
        vm.mockCall(
            script.ink().L2_PRICE_ORACLE,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1.11e8), block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _run(L2Harness script) internal {
        script.run();
        string memory name = script.ink().NAME;
        _removeOutput(string.concat(name, "_L2_GrantMinter_Schedule.json"));
        _removeOutput(string.concat(name, "_L2_GrantMinter_Execute.json"));
    }

    function _removeOutput(string memory file) private {
        vm.removeFile(string.concat("./output/", file));
    }

    function _proxyAdminOwner(address proxy) private view returns (address) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ADMIN_SLOT))))).owner();
    }

    function _assertControlledBy(address proxy, address timelock) private view {
        assertEq(Ownable(proxy).owner(), timelock, "owner");
        assertEq(_proxyAdminOwner(proxy), timelock, "ProxyAdmin owner");
    }

    function _assertFourDvns(bytes memory config, address[4] memory dvns) private pure {
        UlnConfig memory uln = abi.decode(config, (UlnConfig));
        assertEq(uln.confirmations, 45, "confirmations");
        assertEq(uln.requiredDVNCount, 4, "required DVN count");
        assertEq(uln.optionalDVNCount, 0, "optional DVN count");
        for (uint256 i = 0; i < 4; i++) {
            assertEq(uln.requiredDVNs[i], dvns[i], "DVN");
        }
    }
}
