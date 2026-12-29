// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {EtherfiL2ExchangeRateProvider} from "../contracts/native-minting/EtherfiL2ExchangeRateProvider.sol";
import {L2ExchangeRateProviderUpgradeable} from
    "../contracts/native-minting/layerzero-base/L2ExchangeRateProviderUpgradeable.sol";

contract MockFeed {
    int256 public answer;
    uint256 public updatedAt;
    uint8 public immutable decimals;

    constructor(uint8 _decimals) {
        decimals = _decimals;
    }

    function set(int256 _answer, uint256 _updatedAt) external {
        answer = _answer;
        updatedAt = _updatedAt;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

contract EtherfiL2ExchangeRateProviderTest is Test {
    address constant ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    uint128 constant MIN_RATE = 1.10e18;
    uint128 constant MAX_RATE = 1.20e18;
    uint32 constant FRESH_PERIOD = 1 days;

    EtherfiL2ExchangeRateProvider provider;
    MockFeed feed;
    address owner = makeAddr("owner");

    function setUp() public {
        vm.warp(1_800_000_000);
        provider = _deployProvider();
        feed = new MockFeed(18);
        feed.set(1.1113e18, block.timestamp);
        vm.startPrank(owner);
        provider.setRateParameters(ETH, address(feed), 0, FRESH_PERIOD);
        provider.setRateBounds(ETH, MIN_RATE, MAX_RATE);
        vm.stopPrank();
    }

    function _deployProvider() internal returns (EtherfiL2ExchangeRateProvider) {
        address impl = address(new EtherfiL2ExchangeRateProvider());
        bytes memory init = abi.encodeCall(EtherfiL2ExchangeRateProvider.initialize, (owner));
        return EtherfiL2ExchangeRateProvider(address(new ERC1967Proxy(impl, init)));
    }

    function _expectOutOfBounds(uint256 rate) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__RateOutOfBounds.selector,
                rate,
                MIN_RATE,
                MAX_RATE
            )
        );
    }

    function test_convertsInsideBounds() public view {
        assertEq(provider.getConversionAmount(ETH, 1.1113e18), 1e18);
        assertEq(provider.getConversionAmountUnsafe(ETH, 1.1113e18), 1e18);
    }

    function test_acceptsExactBounds() public {
        feed.set(int256(uint256(MIN_RATE)), block.timestamp);
        provider.getConversionAmount(ETH, 1 ether);
        feed.set(int256(uint256(MAX_RATE)), block.timestamp);
        provider.getConversionAmount(ETH, 1 ether);
    }

    function test_revertsOneWeiOutsideBounds() public {
        feed.set(int256(uint256(MIN_RATE)) - 1, block.timestamp);
        _expectOutOfBounds(MIN_RATE - 1);
        provider.getConversionAmount(ETH, 1 ether);

        feed.set(int256(uint256(MAX_RATE)) + 1, block.timestamp);
        _expectOutOfBounds(MAX_RATE + 1);
        provider.getConversionAmount(ETH, 1 ether);
    }

    function test_revertsOnNearZeroAnswer_bothPaths() public {
        feed.set(1, block.timestamp);
        _expectOutOfBounds(1);
        provider.getConversionAmount(ETH, 1 ether);
        _expectOutOfBounds(1);
        provider.getConversionAmountUnsafe(ETH, 1 ether);
    }

    function testFuzz_neverMintsMoreThanMinRateAllows(int256 answer, uint96 amountIn) public {
        feed.set(answer, block.timestamp);
        try provider.getConversionAmount(ETH, amountIn) returns (uint256 amountOut) {
            assertLe(amountOut, uint256(amountIn) * 1e18 / MIN_RATE);
        } catch {}
    }

    function test_boundsApplyAfterDecimalScaling() public {
        MockFeed feed8 = new MockFeed(8);
        vm.prank(owner);
        provider.setRateParameters(ETH, address(feed8), 0, FRESH_PERIOD);

        feed8.set(1.1113e8, block.timestamp);
        assertEq(provider.getConversionAmount(ETH, 1.1113e18), 1e18);

        feed8.set(1.0999e8, block.timestamp);
        _expectOutOfBounds(1.0999e18);
        provider.getConversionAmount(ETH, 1 ether);
    }

    function test_revertsWithoutBounds() public {
        EtherfiL2ExchangeRateProvider fresh = _deployProvider();
        vm.prank(owner);
        fresh.setRateParameters(ETH, address(feed), 0, FRESH_PERIOD);
        vm.expectRevert(
            abi.encodeWithSelector(
                EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__NoRateBounds.selector, ETH
            )
        );
        fresh.getConversionAmount(ETH, 1 ether);
    }

    function test_revertsOnFutureTimestamp() public {
        feed.set(1.1113e18, block.timestamp + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__FutureTimestamp.selector,
                block.timestamp + 1
            )
        );
        provider.getConversionAmount(ETH, 1 ether);
    }

    function test_keepsFreshnessAndPositiveAnswerChecks() public {
        feed.set(1.1113e18, block.timestamp - FRESH_PERIOD);
        provider.getConversionAmount(ETH, 1 ether);

        feed.set(1.1113e18, block.timestamp - FRESH_PERIOD - 1);
        vm.expectRevert(L2ExchangeRateProviderUpgradeable.L2ExchangeRateProvider__OutdatedRate.selector);
        provider.getConversionAmount(ETH, 1 ether);

        feed.set(-1, block.timestamp);
        vm.expectRevert(EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__InvalidRate.selector);
        provider.getConversionAmount(ETH, 1 ether);
    }

    function test_setRateBounds_rejectsBadBounds() public {
        uint128[2][3] memory bad = [[uint128(1e18 - 1), 2e18], [uint128(1.2e18), 1.1e18], [uint128(0), 0]];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    EtherfiL2ExchangeRateProvider.EtherfiL2ExchangeRateProvider__InvalidRateBounds.selector,
                    bad[i][0],
                    bad[i][1]
                )
            );
            vm.prank(owner);
            provider.setRateBounds(ETH, bad[i][0], bad[i][1]);
        }
    }

    function test_setRateBounds_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, address(this)));
        provider.setRateBounds(ETH, MIN_RATE, MAX_RATE);
    }
}
