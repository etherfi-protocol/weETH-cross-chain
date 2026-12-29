// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {EtherfiL2ExchangeRateProvider} from "../contracts/native-minting/EtherfiL2ExchangeRateProvider.sol";
import {EtherFiTimelock} from "../contracts/EtherFiTimelock.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

interface IUpgradeAdmin {
    function owner() external view returns (address);
    function upgradeAndCall(address proxy, address impl, bytes calldata data) external payable;
}

/**
 * @dev Forks Optimism and Base, then upgrades the live rate provider through the timelock in one batch:
 * the new implementation and the first bounds. Skipped unless the fork RPC is set.
 *
 *   OP_FORK_RPC=... BASE_FORK_RPC=... forge test --match-path test/L2RateBoundsUpgrade.t.sol -vv
 */
contract L2RateBoundsUpgradeTest is Test {
    address constant ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    EtherFiTimelock constant TIMELOCK = EtherFiTimelock(payable(0x851Dd540f4D2Ec78120De0a0cc87B21EdE5Df5C6));

    /// @dev Canonical controller Safe, the timelock's proposer and executor on both chains.
    address constant CONTROLLER_SAFE = 0x7a00657a45420044bc526B90Ad667aFfaee0A868;
    address constant OP_PROVIDER = 0xAaE0d7D8147C9f2C39A0B19974f8E684fA2bbA6f;
    address constant BASE_PROVIDER = 0xF2c5519c634796B73dE90c7Dc27B4fEd560fC3ca;

    // Example bounds: 0.5% under and 5% over the rate at the time of the fork.
    uint256 constant BELOW_BPS = 50;
    uint256 constant ABOVE_BPS = 500;

    function test_optimism_upgradeThroughTimelock() public {
        _fork("OP_FORK_RPC");
        _upgradeAndCheck(EtherfiL2ExchangeRateProvider(OP_PROVIDER));
    }

    function test_base_upgradeThroughTimelock() public {
        _fork("BASE_FORK_RPC");
        _upgradeAndCheck(EtherfiL2ExchangeRateProvider(BASE_PROVIDER));
    }

    function _fork(string memory rpcEnv) internal {
        string memory rpc = vm.envOr(rpcEnv, string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
    }

    function _upgradeAndCheck(EtherfiL2ExchangeRateProvider provider) internal {
        IUpgradeAdmin admin = IUpgradeAdmin(address(uint160(uint256(vm.load(address(provider), ADMIN_SLOT)))));
        assertEq(admin.owner(), address(TIMELOCK), "ProxyAdmin is not on the timelock");
        assertEq(provider.owner(), address(TIMELOCK), "provider is not on the timelock");

        address feed = provider.getRateParameters(ETH).rateOracle;
        (, int256 answer,,,) = IAggregatorV3(feed).latestRoundData();
        uint256 rate = uint256(answer) * 1e18 / 10 ** IAggregatorV3(feed).decimals();
        uint256 amountOutBefore = provider.getConversionAmountUnsafe(ETH, 100 ether);
        bytes32 paramsBefore = keccak256(abi.encode(provider.getRateParameters(ETH)));
        uint128 minRate = uint128(rate * (10_000 - BELOW_BPS) / 10_000);
        uint128 maxRate = uint128(rate * (10_000 + ABOVE_BPS) / 10_000);

        _runBatch(admin, provider, minRate, maxRate);

        _mockFeed(feed, answer, block.timestamp);
        assertEq(keccak256(abi.encode(provider.getRateParameters(ETH))), paramsBefore, "rate parameters moved");
        assertEq(provider.owner(), address(TIMELOCK), "owner moved");
        assertEq(provider.getConversionAmount(ETH, 100 ether), amountOutBefore, "price changed");

        _mockFeed(feed, 1, block.timestamp);
        vm.expectRevert(
            abi.encodeWithSelector(
                EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__RateOutOfBounds.selector,
                1e18 / 10 ** IAggregatorV3(feed).decimals(),
                minRate,
                maxRate
            )
        );
        provider.getConversionAmount(ETH, 100 ether);
    }

    function _runBatch(
        IUpgradeAdmin admin,
        EtherfiL2ExchangeRateProvider provider,
        uint128 minRate,
        uint128 maxRate
    ) internal {
        address impl = address(new EtherfiL2ExchangeRateProvider());
        address[] memory targets = new address[](2);
        bytes[] memory payloads = new bytes[](2);
        (targets[0], targets[1]) = (address(admin), address(provider));
        payloads[0] = abi.encodeCall(IUpgradeAdmin.upgradeAndCall, (address(provider), impl, ""));
        payloads[1] = abi.encodeCall(EtherfiL2ExchangeRateProvider.setRateBounds, (ETH, minRate, maxRate));

        uint256 delay = TIMELOCK.getMinDelay();
        vm.startPrank(CONTROLLER_SAFE);
        TIMELOCK.scheduleBatch(targets, new uint256[](2), payloads, bytes32(0), bytes32(0), delay);
        vm.warp(block.timestamp + delay);
        TIMELOCK.executeBatch(targets, new uint256[](2), payloads, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    function _mockFeed(address feed, int256 answer, uint256 updatedAt) internal {
        vm.mockCall(
            feed,
            abi.encodeCall(IAggregatorV3.latestRoundData, ()),
            abi.encode(uint80(1), answer, updatedAt, updatedAt, uint80(1))
        );
    }
}
