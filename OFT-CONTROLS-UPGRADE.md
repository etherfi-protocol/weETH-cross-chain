# weETH OFT controls upgrade

This upgrade adds incident controls to the weETH L2 OFT (`EtherfiOFTUpgradeable`) and the Ethereum
adapter (`EtherfiOFTAdapterUpgradeable`). Every control is off after the upgrade, except the
address zero check. Governance turns each one on separately.

## What changes

| Control | What it does | Who can use it | Code |
|---------|--------------|----------------|------|
| Global pause (`pauseBridge`) | Exists today. Stops sends and receives. On the L2 token it now also stops `mint`, so the native-minting sync pool cannot mint while the bridge is paused. | `PAUSER` pauses, `UNPAUSER` unpauses. | OpenZeppelin `Pausable` (unchanged) |
| Lane pause (`setLanePaused`) | Pauses one peer chain in both directions. Other lanes keep working. A message for a paused lane stays in the endpoint and delivers after the unpause. Setting the state a lane already has reverts. | `PAUSER` pauses, `UNPAUSER` unpauses. | Custom, the shared `LanePause.sol` used by every ether.fi OFT repo |
| Blacklist and whitelist | Blocks addresses from transferring, receiving, minting and bridging out. Modes: Open (default), Blacklist, Whitelist. The lists are enumerable (`getBlacklist`, `blacklistedCount`). | `BLACKLISTER` and `WHITELISTER` edit the lists. The owner picks the mode. | LayerZero `AllowlistBaseUpgradeable` 4.0.27 |
| Credit redirect | Sends bridged tokens meant for a blocked recipient to an escrow, so the LayerZero message still completes. Must be set before a non-Open mode, and cannot be cleared while one is on. The config points at this contract as the allowlist. | Owner | LayerZero `CreditRedirectBaseUpgradeable` 4.0.27 |
| Per-lane rate limits | Exist today. Unchanged. | Owner | `PairwiseRateLimiter` (unchanged) |
| Aggregate inbound cap (adapter only) | One inbound limit shared by every lane, checked next to the lane's own limit. Stored in `PairwiseRateLimiter` under key `AGGREGATE_INBOUND_EID` (0, which is no LayerZero endpoint id). | Owner, with `setInboundRateLimits` | `PairwiseRateLimiter` (unchanged), plus one call in `_credit` |
| Address zero recipient | `quoteSend` and `send` revert with `ZeroRecipient` when the low 20 bytes of the recipient are empty. An inbound message to address zero completes without minting or releasing anything and emits `UndeliverableCredit`. | Always on | Custom, in `OFTControls` |
| Message operator calls | `skip`, `clear`, `nilify` and `burn` call the endpoint as the OApp, so a stuck or bad packet can be handled without the timelock. | `MESSAGE_OPERATOR` | Custom, in `OFTControls` |
| Revoke a pauser (`revokePauser`) | Removes `PAUSER` from one address. It cannot grant anything or touch another role, and it reverts with `NotPauser` when the address holds no `PAUSER`. | `UNPAUSER` | Custom, one function per role system |
| Block a pathway (`blockPathway`) | The OApp sets its own send and receive library for one lane to LayerZero's `BlockedMessageLib`, with no grace period. Nothing new is sent or verified on that lane. There is no unblock function. | `UNPAUSER` blocks. Only the LayerZero delegate (the owner timelock) sets the libraries back. | Custom, in `OFTControls` |

The adapter sets the aggregate inbound cap in the upgrade transaction itself, through
`ProxyAdmin.upgradeAndCall` and `initializeAggregateInboundLimit` (`reinitializer(3)`, callable only by
the ProxyAdmin). An unset `PairwiseRateLimiter` entry has a limit of 0 and blocks, so a cap set later
would stop every inbound transfer between the upgrade and the owner's call. The ProxyAdmin owner on
Ethereum (10-day timelock) is not the adapter owner (48-hour timelock), so the owner cannot set it in
the same batch. The initializer reverts on a limit or window of 0. `UpgradeBatch.s.sol` takes the value
from `aggregateInboundLimit` and `aggregateInboundWindow` in `registry/oft-controls.json` and fails if
either is missing, empty or 0. It also prints the cap that binds nothing under the adapter's live lane
limits (at least their sum, refilling at least as fast as all lanes together) and notes when the policy
value is below it. The policy holds 37,320 weETH per 4 hours, which is that value on 2026-12-23 (the
lane limits sum to 37,110), so the cap binds nothing until the owner lowers it.

## Roles and who holds them

Role ids on the L2 token (Solady `EnumerableRoles`): `MINTER` 1, `PAUSER` 2 and `UNPAUSER` 3 exist
today. New: `BLACKLISTER` 4, `WHITELISTER` 5, `MESSAGE_OPERATOR` 6. The adapter uses OpenZeppelin
`AccessControl` roles named `keccak256("<NAME>_ROLE")` for the same names. Only the owner grants
roles on both contracts, as today. The owner revokes any role; `UNPAUSER` can also revoke `PAUSER`
with `revokePauser`, and nothing else.

`registry/oft-controls.json` holds the assignment below. I read the current holders on-chain on
2026-10-23 and read `UNPAUSER`, `PAUSER`, the owner and the LayerZero delegate again on 2026-12-23
(`roleHolders` on the Solady chains, `hasRole` on the OpenZeppelin chains and Ethereum). Nothing
changed.

| Role | Holder after the upgrade | Today on-chain |
|------|--------------------------|----------------|
| `PAUSER` | `0x9AF1298993DC1f397973C62A5D47a284CF76844D` on every chain. It is an EOA. | Same on every chain |
| `UNPAUSER` | Canonical Controller Safe `0x7a00657a…` on every L2. Operating Safe `0x2aCA7102…` on Ethereum. | Canonical on Base, Avalanche, Ink, Monad, Robinhood, Stable, Arc. A legacy Safe on OP (`0x764682c7…`), BNB (`0xD568c4D4…`), Linea (`0xe4ff196C…`), Unichain (`0xe54449CB…`), HyperEVM (`0xf27128a5…`) and Plasma (`0x8faD84C9…`). Operating Safe on Ethereum. |
| `MINTER` | Native-minting sync pool: Base `0xc38e046d…`, OP `0xC9475e18…`. None elsewhere. | Same |
| `BLACKLISTER`, `WHITELISTER` | The same Safe as `UNPAUSER`. Both do nothing while the mode is Open. | New |
| `MESSAGE_OPERATOR` | Not chosen yet. The policy leaves it empty and the script skips the grant until it is set. | New |

Moving `UNPAUSER` to the canonical Safe on the six legacy-Safe chains is the fix the 2026-09-23
unpauser audit recommended. It needs no extra batch, because the 8 chains still on OpenZeppelin
roles must re-grant every role in the upgrade batch anyway.

Governance on-chain:

| Chain | ProxyAdmin owner | OFT owner and LayerZero delegate | Proposer, executor, canceller |
|-------|------------------|----------------------------------|-------------------------------|
| Ethereum | `0x9f26d4C9…`, 10 day delay | `0xcD425f44…`, 48 hour delay | Upgrade Safe `0xcdd57D11…` and operating Safe `0x2aCA7102…` |
| Every L2 | `0x851Dd540…`, 72 hour delay (Stable: `0xd2D4171A…`) | The same timelock | Canonical Safe `0x7a00657a…` |

On the L2s the ProxyAdmin and the OFT share a timelock, so the upgrade and the role grants go in one
batch. Ethereum needs two batches because its timelocks differ.

### What `UNPAUSER` can do after the upgrade

`UNPAUSER` holds the controls that need to act faster than the owner timelock but that a stolen key
should not be able to turn against users:

- Unpause the bridge and unpause a lane (as before).
- Revoke `PAUSER` from a lost or misbehaving key (`revokePauser`). Before this, removing a pauser
  took the owner timelock: 48 hours on Ethereum, 72 hours on the L2s.
- Block a pathway (`blockPathway`). The LayerZero delegate on every chain is the OFT owner
  timelock, so before this a library switch also took 48 or 72 hours. Unblocking still does: there
  is no unblock function, and only the delegate can set the send and receive libraries back.

After the upgrade `UNPAUSER` is the canonical Controller Safe `0x7a00657a45420044bc526B90Ad667aFfaee0A868`
on every L2 and the operating Safe `0x2aCA71020De61bb532008049e1Bd41E451aE8AdC` on Ethereum. On the
six legacy-Safe chains the legacy Safe loses `UNPAUSER` with the move to Solady roles.

## Not included

- A timed guardian pause (`pauseBridgeUntil`). The plain pause with a separate `UNPAUSER` covers it.
- `recoverFunds`. A blacklisted holder's tokens stay frozen until the address is cleared.
- A guardian that can only lower rate limits. The owner changes limits.
- A bridge fee.
- An unblock for `blockPathway`. Restoring a lane's libraries stays with the LayerZero delegate,
  the owner timelock.

## What does not change

- Every existing function, event and role stays. A diff of the ABI against `master` shows additions
  only, with one exception: the OpenZeppelin 5.3.0 bump drops three library errors from the ABI
  (`AddressEmptyCode`, `AddressInsufficientBalance`, `FailedInnerCall`). OpenZeppelin replaced them
  with `FailedCall` and `InsufficientBalance`. Only a tool that decodes those three revert reasons
  notices.
- `PairwiseRateLimiter` and `PausableUntil` are the same as on `master`.
- The sequential storage slots stay the same: the two `PairwiseRateLimiter` mappings at slots 0
  and 1 (`forge inspect ... storageLayout` lists only those two). All new state lives in namespaced
  (ERC-7201) storage: `etherfi.storage.LanePause` (slot `0x577f33f7…07ba00`, checked in
  `test_LanePause_StorageSlotIsTheSharedNamespace`) and the LayerZero allowlist and credit redirect
  namespaces.
- With the defaults (Open mode, no credit redirect, no pause, no lane pause), `send`, `quoteSend`,
  `quoteOFT` and `lzReceive` return the same results as before for every recipient except address zero.

## How it is built

`contracts/OFTControls.sol` wires the LayerZero modules and `contracts/LanePause.sol` in and holds the
message operator calls. Both contracts inherit it and map its roles to their own role system.

From LayerZero (`@layerzerolabs/utils-upgradeable-evm-contracts` 4.0.27, MIT), the Base modules,
which have no access control of their own: `AllowlistBaseUpgradeable` and
`CreditRedirectBaseUpgradeable`. Each internal setter sits behind a thin external function that
checks the repo's existing roles.

Custom code, and why:

- Lane pause (`LanePause.sol`, 28 code lines, the same file in every ether.fi OFT repo so it is
  reviewed once). LayerZero's `PauseByIDBaseUpgradeable` cannot be inherited next to
  OpenZeppelin `Pausable`: `IPauseByID` declares `error Paused(uint256)`, which collides with
  OpenZeppelin's `event Paused(address)`, and both define a `whenNotPaused` modifier. LayerZero's
  `PauseBaseUpgradeable` collides with `PauseByIDBaseUpgradeable` the same way.
- Message operator calls (about 20 lines). LayerZero's `OAppMessagingChannelBaseUpgradeable` needs
  the newer LayerZero OApp base, which these proxies do not run.
- `blockPathway` (3 lines) and the `BLOCKED_LIB` immutable. LayerZero has no module for an OApp to
  block its own lane. `BLOCKED_LIB` is a constructor argument, not a caller argument, because a
  registered library other than `BlockedMessageLib` could still verify messages under weaker
  settings. The constructor rejects address 0, which the endpoint reads as "use the default
  library".
- `revokePauser` (2 lines per contract). Solady `EnumerableRoles` has no role-admin mechanism and the
  adapter's `grantRole` and `revokeRole` are owner-only, so each contract gets one function that can
  only remove `PAUSER`.
- Aggregate inbound cap (one check plus a 7-line reinitializer). LayerZero's
  `RateLimiterBaseUpgradeable` cannot be inherited next to `PairwiseRateLimiter`: both declare
  structs named `RateLimit` and `RateLimitConfig`. Reusing `PairwiseRateLimiter` keeps it unchanged.
- The credit redirect guard in `setAllowlistMode` and `setCreditRedirectConfig` (2 lines).
- A transfer checks the sender and the recipient. It does not check a blocked spender, which can
  only move tokens whose owner approved it.

Size (runtime bytes, optimizer runs 200, limit 24,576): the L2 token is 23,353 (1,223 to spare)
and the adapter 21,858 (2,718 to spare).

OpenZeppelin moves from 5.0.1 and 5.0.2 to 5.3.0. The bump changes the bytecode of every contract
this repo rebuilds, so rebuilding a contract this PR does not upgrade no longer reproduces its
deployed bytecode. The contracts this PR does upgrade change anyway. The 2026-09 comparison of the
deployed OFT implementations against `master` already found that most chains do not rebuild to the
deployed bytecode.

## Behavior to know before rollout

- The 8 chains still on the old OpenZeppelin role system (Base, OP, BNB, Linea, Unichain,
  Avalanche, HyperEVM, Plasma) move to the Solady role system when they take this
  implementation. Existing `PAUSER`, `UNPAUSER` and `MINTER` holders are not carried over. The
  batch re-grants them. `grantRole` and `hasRole(bytes32,address)` disappear on those chains.
  Ethereum, Ink, Monad, Robinhood, Stable and Arc keep their roles.
- Whoever holds `BLACKLISTER` can freeze any address once the owner sets Blacklist mode. Grant it
  to a Safe, not a key.
- A global pause on the L2 token also stops the sync pool's `mint`. A sync-pool deposit on Base or
  OP reverts while the bridge is paused.
- `setAllowlistMode` reverts for Blacklist or Whitelist until `setCreditRedirectConfig` sets an
  escrow. Set the config's allowlist to the OFT's own address.
- A message to address zero that is stuck in the endpoint today can be executed by anyone after the
  upgrade. It credits nobody. The tokens stay burned on the source L2, or locked in the adapter when
  they were sent from Ethereum, and the adapter then holds more weETH than the L2s can redeem.
- `MESSAGE_OPERATOR` can drop a verified packet with `clear` or `burn`. The tokens of a dropped
  inbound packet are never credited on this chain, and on the source chain they stay burned or
  locked. Grant it to a Safe.
- `blockPathway` stops new packets, not ones already verified. A packet verified before the block
  can still execute. Pause the lane (or the bridge) as well to hold those; they deliver after the
  unpause. Outbound, `quoteSend` and `send` revert on the blocked lane.
- `blockPathway` reverts with LayerZero's `LZ_SameValue` when the lane's send or receive library is
  already `BLOCKED_LIB`, including a lane the delegate blocked on one side only.
- Unblocking takes the delegate's timelock: 48 hours on Ethereum, 72 hours on the L2s. The batch
  calls `endpoint.setSendLibrary` and `endpoint.setReceiveLibrary` with the lane's previous
  libraries (grace period 0).
- A revoked pauser keeps every other role it holds. The owner grants `PAUSER` again through the
  timelock.

## Scripts

All three read the chain from `registry/chains.json` through `TARGET_CHAIN`.

1. `scripts/oft-controls/DeployImpl.s.sol` deploys the implementation through the CREATE3
   factory, so it lands at the same address on every chain. It reads the endpoint and
   `BLOCKED_LIB` from the registry, checks the immutables, and skips a chain that already has it.
   It fails unless `BLOCKED_LIB` equals the endpoint's own `blockedLibrary()`, the
   `BlockedMessageLib` the endpoint deployed and registered in its constructor.

   ```bash
   TARGET_CHAIN=base forge script scripts/oft-controls/DeployImpl.s.sol --rpc-url <rpc> --broadcast
   ```

2. `scripts/oft-controls/UpgradeBatch.s.sol` builds the timelock batches from live state and writes
   Safe bundles to `output/oft-controls/<chain>-<batch>-{schedule,execute}.json`.

   ```bash
   TARGET_CHAIN=base OFT_CONTROLS_IMPL=0x... forge script scripts/oft-controls/UpgradeBatch.s.sol --rpc-url <rpc>
   ```

   It gates on what it reads:
   - The timelocks are the live owners of the ProxyAdmin and the OFT. The proposer and executor
     are the first addresses in the policy that hold those roles on the timelock.
   - It refuses to run if the registry ProxyAdmin is not the proxy's admin, the implementation
     has the wrong endpoint, its `BLOCKED_LIB` is not the endpoint's `blockedLibrary()`, or the
     proxy already runs this implementation.
   - It grants a role only when the holder does not hold it, so no call is a no-op that could
     revert at execution. A policy minter that does not hold `MINTER` today is skipped.
   - An empty address in the policy skips that role and prints why.
   - On Ethereum it reads the aggregate cap from the policy and fails if it is missing, empty or 0.
     It compares it with every registry lane's live inbound limit on the adapter.

3. `tools/anvil-oft-controls.sh` rehearses the whole thing on two anvil forks (Ethereum and Base):

   ```bash
   tools/anvil-oft-controls.sh
   ```

   It deploys the implementations, builds the bundles, schedules them as the real proposers,
   waits out the real delays, executes them, and checks that every read from before the upgrade
   is unchanged and the roles and the aggregate cap are set. Then it sends real messages between
   the forks, in both directions, and relays each packet through the destination endpoint. It uses
   the new controls on those messages: a global pause that also stops a sync-pool mint, a lane
   pause with a message that survives it, a message operator clearing a verified packet, a
   blacklist that redirects to escrow and blocks bridging, a lowered aggregate cap that holds a
   packet until it is raised, and a final check that the Base supply and the adapter's locked
   weETH moved by the same amount. It needs an RPC that serves historical state. It defaults to
   the Tenderly gateways. Set `ETH_RPC` and `BASE_RPC` to use others.

## Test

Unit tests, 77 tests, no network. They include `OFTControlsAttacks.t.sol`, which tries to abuse
each control:

```bash
forge test --match-path 'test/OFTControls{L2,Adapter,Attacks}.t.sol'
```

Fork tests run `UpgradeBatch.s.sol` on each live chain and push its bundles through the real
timelocks: the proposer Safe schedules, an execute one second early reverts, and the executor runs
it after the real delay. Right after the upgrade step, before any other batch, they check that every
read from before is unchanged, that a small inbound transfer from every registry chain with a peer and
a nonzero inbound limit delivers (20 lanes on Ethereum, 75 across the 14 chains), and that a lane with
a peer but no limit reverts. Then they check that `quoteSend`, `send` and `lzReceive` work through the
real endpoint, the policy holders can use each control, two lanes together trip a lowered aggregate
cap on Ethereum, and the message operator calls act on packets verified on the live endpoint by the
live receive library. Last, `UNPAUSER` revokes the policy pauser (which then cannot pause the bridge or
a lane, while every other role stays) and blocks the test lane: the old receive library can no longer
verify, `quoteSend` and `send` revert on that lane, a packet verified before the block still executes
unless the lane is paused, another lane still sends and receives, and the delegate restores the lane.
Each test reads `WEETH_RPC_<chain>` when set and the registry RPC otherwise. Run them one at a time:

```bash
forge test --match-path test/OFTControlsUpgradeFork.t.sol --match-test 'test_Fork_(ethereum|base|ink)' --threads 1
forge test --match-path test/OFTControlsUpgradeFork.t.sol --match-test hyperEVM --disable-block-gas-limit
forge test --match-path test/OFTControlsUpgradeFork.t.sol --match-test monad --network monad
```

The before and after reads include `getAmountCanBeSent` and `getAmountCanBeReceived` on the test lane.
When a live transfer on that lane is still in flight at the fork block, its limit refills across the
timelock wait and the read changes. That happened on OP on 2026-12-23; the test passed at block
161200000 (`WEETH_FORK_BLOCK_op`, with an archive RPC in `WEETH_RPC_op`).

## BlockedMessageLib per chain

`registry/chains.json` holds `BLOCKED_LIB` for each live chain, taken from LayerZero's deployment
metadata (`blockedMessageLib`). On 2026-12-23 I checked each one read-only on the chain: the endpoint
reports it as registered (`isRegisteredLibrary`), it is the endpoint's own `blockedLibrary()`,
`version()` returns `(2^64-1, 255, 2)` and `messageLibType()` returns 2 (send and receive), which is
LayerZero's `BlockedMessageLib`. The runtime code hash matches across chains in two groups, one per
endpoint build.

| Chains | `BLOCKED_LIB` | Code hash (prefix) |
|--------|---------------|--------------------|
| Ethereum, Base, OP, BNB, Linea, Avalanche | `0x1ccBf0db9C192d969de57E25B3fF09A25bb1D862` | `0x90084c8f` |
| Unichain, Plasma, Stable, Monad, Robinhood, Arc | `0xC1cE56B2099cA68720592583C7984CAb4B6d7E7a` | `0xd969399a` |
| HyperEVM | `0xf540D892BC671f08E0B1c5B61185c53c2211e8f7` | `0xd969399a` |
| Ink | `0x796862C4849662BfC30FE7559780923D519d3192` | `0xd969399a` |

`tools/resolve-chain.mjs` writes `BLOCKED_LIB` for a new chain, and the new-chain deploy scripts pass
it to the implementation constructor.

## Rollout

This PR changes contracts, scripts and tests. The rollout is separate. Steps, with owners:

1. Fill in `messageOperator` in `registry/oft-controls.json`. Owner: ether.fi security.
2. Audit the implementation. Owner: ether.fi security.
3. Deploy the implementation on each chain with `DeployImpl.s.sol`. Owner: deployer.
4. Per chain, run `UpgradeBatch.s.sol` from live state and propose the schedule bundle. Owner: the
   proposer Safe for that timelock. Ethereum has two bundles. Schedule the second after the
   upgrade executes.
5. After the delay, execute the bundle, then run `tools/verify-deployment.mjs` against the chain.
6. Before a non-Open mode, set the credit redirect config with the owner.
