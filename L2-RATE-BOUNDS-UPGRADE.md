# L2 mint rate bounds: upgrade steps

`EtherfiL2ExchangeRateProvider` rejects a feed answer outside the bounds the owner set for the token, and an
answer dated in the future. A token with no bounds has no usable rate, so native minting stops until they are set.

Prerequisites: the new implementation is deployed and verified, and you have the live feed rate for the chain.

## Steps, per chain (Optimism, Base)

1. Read the current rate from the feed in `getRateParameters(0xEeee…EEeE).rateOracle`.
2. Choose `minRate` and `maxRate` in 1e18 precision. `minRate` caps over-minting: a floor 0.5% under the live rate
   lets a wrong feed over-mint by about 0.5%. `maxRate` protects depositors, who also set `minAmountOut`, so it can be wide.
3. Schedule one timelock batch from the controller Safe with both calls, in this order:
   1. `ProxyAdmin.upgradeAndCall(provider, newImplementation, "")`
   2. `provider.setRateBounds(0xEeee…EEeE, minRate, maxRate)`
4. Wait 72 hours and execute the batch.
5. Call `getConversionAmount(0xEeee…EEeE, 1e18)` and compare it with the value before the upgrade.

Done when step 5 matches and `getRateBounds` returns the chosen values on both chains.

`test/L2RateBoundsUpgrade.t.sol` runs this batch on Optimism and Base forks.

## After the upgrade

- The rate grows with staking rewards. Raise both bounds before the rate reaches `maxRate`, and allow for the 72 hour
  timelock. Alert on the distance from the live rate to each bound.
- A slash that takes the rate under `minRate` stops minting until the owner sets new bounds.
- A wrong answer inside the bounds still passes.
