# Native minting: move upgrade authority to the upgrade timelock

Today the native-minting proxies are upgradeable by the chain's **controller
Safe directly, with no timelock delay**. This change moves that upgrade
authority to the upgrade timelock so an implementation swap inherits the same
delay as the rest of governance.

Scope: Ethereum and Optimism (the chains requested).

## What moves

| Chain | Contract | ProxyAdmin | New owner (upgrade timelock) |
|-------|----------|------------|------------------------------|
| Ethereum | L1 sync pool (`0xD78987…`) | `0xDBf6bE12…` | `0x9f26d4…` (10-day) |
| Optimism | L2 sync pool (`0xC9475e…`) | `0xecA0b8…` | `0x851Dd5…` (canonical L2) |
| Optimism | exchange-rate provider (`0xAaE0d7…`) | `0x5ab0DC…` | `0x851Dd5…` |
| Optimism | rate limiter (`0x9685Ff…`) | `0xc706AC…` | `0x851Dd5…` |

Each transaction is `ProxyAdmin.transferOwnership(<timelock>)`, executed by the
chain's controller Safe.

These four transfers are done: the owners read as the timelocks on 2026-12-24.

The section below covers the authorities the first step did not.

## Transactions (ready for 3CP)

- `output/ethereum-NativeMinting-ProxyAdmin-ToTimelock.json` — L1 controller Safe `0x2aCA71…`, 1 tx.
- `output/optimism-NativeMinting-ProxyAdmin-ToTimelock.json` — OP controller Safe `0x764682…`, 3 txs.

## Verification

`test/NativeMintingUpgradeTimelock.t.sol` forks Ethereum and Optimism, executes
each transfer as the Safe, and asserts (a) the ProxyAdmin owner becomes the
timelock and (b) the Safe can no longer upgrade. `test/L1SyncPoolUpgrade.t.sol`
further proves the L1 sync pool can still be upgraded *through* the timelock
(schedule → wait `minDelay` → execute) after the move.

```bash
forge test --match-path test/NativeMintingUpgradeTimelock.t.sol -vv
forge test --match-path test/L1SyncPoolUpgrade.t.sol -vv
```

## Note

Any upgrade pushed from this repo would ship current-repo logic; the deployed
L1 sync pool implementation is not byte-reproducible from current source
(compiler/source drift), so reconcile that before the first real upgrade.

## Second step: receivers, dummy tokens and pool delegates

This step moves these authorities. Holders read on-chain on 2026-12-24:

| Authority | Lanes | Holder today | What it controls |
|-----------|-------|--------------|------------------|
| L1 receiver ProxyAdmin | Blast, Mode | Controller Safe `0x2aCA71…` | The receiver implementation |
| L1 receiver `owner()` | OP, Base, Linea, Blast, Mode, Scroll, Bera | Controller Safe | The messenger and the sync pool the receiver trusts |
| Dummy token ProxyAdmin | Base, Linea, Blast, Mode | Controller Safe | The token implementation |
| Dummy token `DEFAULT_ADMIN_ROLE` | All seven | Controller Safe | Who holds `MINTER_ROLE` |
| L2 sync pool LayerZero delegate | OP, Base | OP Safe `0x764682…`, controller Safe `0x7a0065…` | The lane's DVNs and message libraries |
| Plasma timelock `DEFAULT_ADMIN_ROLE` | Plasma | The OFT `0xA3D68b…`, next to the timelock itself | The timelock's roles. The OFT has no function that uses this. |

Only OP and Base have a live peer on the L1 sync pool. The Base and Linea receiver
ProxyAdmins are not part of these bundles.

After this step every authority above belongs to the L1 upgrade timelock
`0x9f26d4…` (10 days) or the L2 timelock `0x851Dd5…` (3 days). Removing a dummy
token minter then also takes 10 days.

### Steps

1. Controller Safe `0x2aCA71…` executes
   `output/ethereum-NativeMinting-Receivers-DummyTokens-ToTimelock.json` (27 calls).
2. Safe `0x7a0065…` schedules the three L2 bundles on the L2 timelock:
   - `output/optimism-NativeMinting-Pool-Delegate-ToTimelock-schedule.json`
   - `output/base-NativeMinting-Pool-Delegate-ToTimelock-schedule.json`
   - `output/plasma-Timelock-Revoke-OFT-Admin-schedule.json`
3. After 3 days the same Safe executes the matching `-execute.json` files.

Each bundle holds only calls that change live state on 2026-12-24. Read the
holders again before proposing, and drop a call whose change already happened.

### Verification

`test/NativeMintingOwnersToTimelock.t.sol` replays the bundles as the signing
Safes on forks. It then checks each new holder, that the Safe can no longer upgrade,
and that the L1 sync pool can still mint every dummy token.

```bash
L1_FORK_RPC=... OP_FORK_RPC=... BASE_FORK_RPC=... PLASMA_FORK_RPC=... \
  forge test --match-path test/NativeMintingOwnersToTimelock.t.sol -vv
```

The step is done when all bundles have executed and the holders above read as the
timelocks.
