// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {L2ExchangeRateProviderUpgradeable} from "./layerzero-base/L2ExchangeRateProviderUpgradeable.sol";
import {IAggregatorV3} from "../../interfaces/IAggregatorV3.sol";

/**
 * @dev Prices native minting from a Chainlink-style feed. The pool mints `amountIn / rate`, so a rate that is
 * too low mints weETH that the mainnet lockbox cannot back. Every read must fall inside bounds the owner sets
 * per token. A token without bounds has no usable rate, so an upgrade must set them in the same timelock batch.
 */
contract EtherfiL2ExchangeRateProvider is L2ExchangeRateProviderUpgradeable {
    struct RateBounds {
        uint128 minRate;
        uint128 maxRate;
    }

    /// @custom:storage-location erc7201:etherfi.storage.l2exchangeratebounds
    struct RateBoundsStorage {
        mapping(address => RateBounds) rateBounds;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.l2exchangeratebounds")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant RateBoundsStorageLocation =
        0xdb4b72fd1f852d65c54c0e55f6d1edea0820eecefc547e231fccedde1059d800;

    /// @notice weETH is never worth less than the ETH that was wrapped, so no bound may go below 1e18.
    uint256 public constant MIN_RATE_FLOOR = 1e18;

    error EtherfiL2ExchangeRateProvider__InvalidRate();
    error EtherfiL2ExchangeRateProvider__InvalidRateBounds(uint256 minRate, uint256 maxRate);
    error EtherfiL2ExchangeRateProvider__NoRateBounds(address token);
    error EtherfiL2ExchangeRateProvider__RateOutOfBounds(uint256 rate, uint256 minRate, uint256 maxRate);
    error EtherfiL2ExchangeRateProvider__FutureTimestamp(uint256 updatedAt);

    event RateBoundsSet(address indexed token, uint256 minRate, uint256 maxRate);

    constructor() {
        _disableInitializers();
    }

    function initialize(address owner) external initializer {
        __Ownable_init(owner);
    }

    /**
     * @notice Lowest and highest rate accepted for a token, in 1e18 precision. Both are 0 when unset.
     */
    function getRateBounds(address token) external view returns (uint256 minRate, uint256 maxRate) {
        RateBounds storage bounds = _getRateBoundsStorage().rateBounds[token];
        return (bounds.minRate, bounds.maxRate);
    }

    /**
     * @notice Set the lowest and highest rate accepted for a token. Reads outside them revert, which stops minting.
     * @dev The rate grows with staking rewards, so raise both bounds from time to time to keep `minRate` close.
     * @param token Token address
     * @param minRate Lowest accepted rate, in 1e18 precision, at least MIN_RATE_FLOOR
     * @param maxRate Highest accepted rate, in 1e18 precision
     */
    function setRateBounds(address token, uint128 minRate, uint128 maxRate) external onlyOwner {
        if (minRate < MIN_RATE_FLOOR || maxRate < minRate) {
            revert EtherfiL2ExchangeRateProvider__InvalidRateBounds(minRate, maxRate);
        }
        _getRateBoundsStorage().rateBounds[token] = RateBounds(minRate, maxRate);
        emit RateBoundsSet(token, minRate, maxRate);
    }

    function _getRateBoundsStorage() private pure returns (RateBoundsStorage storage $) {
        assembly {
            $.slot := RateBoundsStorageLocation
        }
    }

    /**
     * @dev Internal function to get rate and last updated time from a rate oracle
     * Will revert if the answer is not positive, is outside the token's bounds, or is dated in the future
     * @param rateOracle Rate oracle contract
     * @param token The token address which the rate is for
     * @return rate The exchange rate in 1e18 precision
     * @return lastUpdated Last updated time
     */
    function _getRateAndLastUpdated(address rateOracle, address token)
        internal
        view
        override
        returns (uint256 rate, uint256 lastUpdated)
    {
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(rateOracle).latestRoundData();

        if (answer <= 0) revert EtherfiL2ExchangeRateProvider__InvalidRate();

        // adjust 'answer' based on Oracle feed's precision to have 1e18 precision
        // rate * 1e18 /  10**oracle.decimals()
        uint8 oracleDecimals = IAggregatorV3(rateOracle).decimals();
        rate = uint256(answer) * 1e18 / 10**oracleDecimals;

        RateBounds memory bounds = _getRateBoundsStorage().rateBounds[token];
        if (bounds.maxRate == 0) revert EtherfiL2ExchangeRateProvider__NoRateBounds(token);
        if (rate < bounds.minRate || rate > bounds.maxRate) {
            revert EtherfiL2ExchangeRateProvider__RateOutOfBounds(rate, bounds.minRate, bounds.maxRate);
        }
        if (updatedAt > block.timestamp) revert EtherfiL2ExchangeRateProvider__FutureTimestamp(updatedAt);

        return (rate, updatedAt);
    }
}
