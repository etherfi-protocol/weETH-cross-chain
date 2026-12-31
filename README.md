# ether.fi's weETH Cross-Chain Contracts

Solidity contracts that take weETH beyond Ethereum mainnet. weETH moves between chains as a
LayerZero V2 OFT: the mainnet `EtherFiOFTAdapter` locks weETH, and each L2 mints the same
amount of `EtherfiOFTUpgradeable`. Every weETH on another chain is backed 1:1 by weETH held
in the adapter.

[Docs](https://etherfi.gitbook.io/etherfi/) ·
[Cross-chain addresses](https://etherfi.gitbook.io/etherfi/developers/contracts-and-integrations/deployed-contracts#cross-chain-token-contracts) ·
[Core protocol contracts](https://github.com/etherfi-protocol/smart-contracts) ·
[Audits](audit/)

## Contracts

| Area | Path | Contracts |
|------|------|-----------|
| OFT | `contracts/` | `EtherfiOFTUpgradeable` (L2 token), `EtherFiOFTAdapterUpgradeable` (mainnet lockbox) |
| Rate limiting | `contracts/` | `PairwiseRateLimiter`, `PausableUntil` |
| OFT controls | `contracts/` | `OFTControls` (lane pause, allowlist, credit redirect, message operator calls) |
| Governance | `contracts/` | `EtherFiTimelock` |
| Native minting | `contracts/native-minting/` | `EtherfiL1SyncPoolETH`, `EtherfiL2ExchangeRateProvider`, `BucketRateLimiter`, `DummyTokenUpgradeable` |
| L2 sync pools | `contracts/native-minting/l2-syncpools/` | OP Stack, Scroll, and Hydra (Berachain) sync pools |
| L1 receivers | `contracts/native-minting/receivers/` | Scroll and Hydra receivers |
| LayerZero base | `contracts/native-minting/layerzero-base/` | Shared messenger, receiver, and sync pool bases |

`contracts/archive` holds retired contracts kept for reference.

Contract addresses on every chain live in the ether.fi docs under
[Cross-chain Token Contracts](https://etherfi.gitbook.io/etherfi/developers/contracts-and-integrations/deployed-contracts#cross-chain-token-contracts).
`registry/chains.json` holds the full per-chain deployment: endpoint, libraries, DVNs, proxy
admin, timelock, and controller Safe.

## Architecture

- **Same address on new chains.** CREATE3 deploys the OFT, its first implementation, the proxy admin,
  and the timelock at one address on every new chain. Only the LayerZero endpoint, libraries,
  DVNs, controller Safe, and peer list change per chain. An upgrade deploys the next implementation with
  CREATE2, so its address depends on the code and on the chain's endpoint and blocked library.
- **DVN policy.** Every pathway requires four DVNs (LayerZero Labs, Nethermind, Horizen, P2P) at
  45 confirmations. Sends from Base also carry the ether.fi DVN as an optional one, on the lanes that
  `optionalSendDvns` lists. `registry/policy.json` holds the policy, and `tools/dvn-policy.test.mjs`
  checks the registry against it.
- **Rate limits.** On every OFT and on the mainnet adapter, `PairwiseRateLimiter` caps how much weETH
  each peer chain can send and receive in a time window.
- **Governance.** Each chain has a controller Safe. Some OFTs are owned by the Safe directly
  (Base, Optimism) and others by a timelock the Safe drives (the Ethereum adapter). Either
  way, changes go through ether.fi's 3CP process.
- **Native minting.** On chains with a sync pool, users deposit ETH on the L2 and receive weETH
  right away. The sync pool later settles the ETH to `EtherfiL1SyncPoolETH` on mainnet, which
  mints the backing weETH.

## Getting started

Requirements: [Foundry](https://book.getfoundry.sh/getting-started/installation), Node.js, and
Yarn.

```bash
git clone https://github.com/etherfi-protocol/weETH-cross-chain.git
cd weETH-cross-chain
yarn build        # yarn install, forge install, forge build
yarn test         # policy tests in tools/, then forge test
yarn test:policy  # policy tests only
```

The build uses Solidity 0.8.22. Tests need `TARGET_CHAIN`, and fork tests read `WEETH_RPC_<chain>` or the public RPC in
`registry/chains.json`:

```bash
TARGET_CHAIN=base forge test
TARGET_CHAIN=base forge test --network monad --match-test monad
```

- `TARGET_CHAIN` names the registry chain that `TargetLoader.t.sol` and `OFTDeployment.t.sol` check.
- Tests on past blocks need `WEETH_RPC_<chain>` with archive state. Forge skips them without it.
- Monad needs the second command. The first one skips its tests.
- `OFT_CONTROLS_UNCHECKED_LANES` lists the chains without a working RPC, for example `blast,swell`. The Ethereum
  test in `OFTControlsUpgradeFork.t.sol` fails when it cannot read a chain that is not on the list.

## Repository layout

| Path | Purpose |
|------|---------|
| `contracts/` | OFT, timelock, rate limiter, and native-minting contracts |
| `test/` | Foundry unit and fork tests |
| `scripts/` | Deploy, upgrade, and Safe transaction scripts |
| `registry/` | Per-chain deployment data and mesh-wide policy |
| `tools/` | Node scripts for 3CP proposals, deployment checks, and contract verification |
| `utils/` | LayerZero and Gnosis helpers, DVN and endpoint metadata |
| `audit/` | Audit reports |

## Runbooks

- [Onboarding a new chain](NEW-CHAIN-ONBOARDING.md): add a chain to the weETH OFT mesh from a
  single registry entry.
- [Native minting upgrade timelock](NATIVE-MINTING-UPGRADE-TIMELOCK.md): move native-minting
  upgrade authority from the controller Safe to the upgrade timelock.
- [weETH OFT controls upgrade](OFT-CONTROLS-UPGRADE.md): what the new OFT and adapter
  implementation adds, who can use each control, and how to roll it out.
- [Cut one chain off](OFT-CONTROLS-UPGRADE.md#cut-one-chain-off): prepare the transactions that stop
  every other chain from exchanging weETH with one chain.

---

<p align="center">Built with ❤️ by the ether.fi team</p>
