# weETH OFT controls upgrade

This upgrade adds incident controls to the weETH L2 OFT (`EtherfiOFTUpgradeable`) and the Ethereum
adapter (`EtherfiOFTAdapterUpgradeable`). After the rollout batches in this document, every upgraded
chain runs Blacklist mode with an empty blacklist and an escrow set. Nothing is paused and nobody is
blocked. The contracts themselves start with every control off except the address zero check, so the
batches are what turns Blacklist mode on.

To cut one chain off in an incident, go to [Cut one chain off](#cut-one-chain-off).

## What changes

| Control | What it does | Who can use it | Code |
|---------|--------------|----------------|------|
| Global pause (`pauseBridge`) | Exists today. Stops sends and receives. On the L2 token it now also stops `mint`, so the native-minting sync pool cannot mint while the bridge is paused. | `PAUSER` pauses, `UNPAUSER` unpauses. | OpenZeppelin `Pausable` (unchanged) |
| Lane pause (`setLanePaused`) | Pauses one peer chain in both directions. Other lanes keep working. A message for a paused lane stays in the endpoint and delivers after the unpause. Setting the state a lane already has does nothing. | `PAUSER` pauses, `UNPAUSER` unpauses. | Custom, the shared `LanePause.sol` used by every ether.fi OFT repo |
| Blacklist and whitelist | Blocks addresses from transferring, receiving, minting and bridging out. Modes: Open (default), Blacklist, Whitelist. The lists are enumerable (`getBlacklist`, `blacklistedCount`). | `BLACKLISTER` and `WHITELISTER` edit the lists. The owner picks the mode. | LayerZero `AllowlistBaseUpgradeable` 4.0.27 |
| Credit redirect | Sends bridged tokens meant for a blocked recipient to an escrow, so the LayerZero message still completes. Must be set before a non-Open mode, and cannot be cleared while one is on. The config must name this contract as the allowlist. The escrow cannot be this contract, and on the adapter it cannot be weETH. | Owner | LayerZero `CreditRedirectBaseUpgradeable` 4.0.27 |
| Per-lane rate limits | Exist today. Unchanged. | Owner | `PairwiseRateLimiter` (unchanged) |
| Aggregate inbound cap (adapter only) | One inbound limit shared by every lane, checked next to the lane's own limit. Stored in `PairwiseRateLimiter` under key `AGGREGATE_INBOUND_EID` (0, which is no LayerZero endpoint id). | Owner, with `setInboundRateLimits` | `PairwiseRateLimiter` (unchanged), plus one call in `_credit` |
| Address zero recipient | `quoteSend` and `send` revert with `ZeroRecipient` when the low 20 bytes of the recipient are empty. An inbound message to address zero completes without minting or releasing anything and emits `UndeliverableCredit`. | Always on | Custom, in `OFTControls` |
| Message operator calls | `clear`, `nilify` and `burn` call the endpoint as the OApp, so a stuck or bad packet can be handled without the timelock. | `MESSAGE_OPERATOR` | Custom, in `OFTControls` |
| Revoke a pauser (`revokePauser`) | Removes `PAUSER` from one address. It cannot grant anything or touch another role, and it reverts with `NotPauser` when the address holds no `PAUSER`. | `UNPAUSER` | Custom, one function per role system |
| Block a pathway (`blockPathway`) | The OApp sets its own send and receive library for one lane to LayerZero's `BlockedMessageLib`, with no grace period. Nothing new is sent or verified on that lane. A side that is already blocked is left alone. There is no unblock function. | `UNPAUSER` blocks. Only the LayerZero delegate (the owner timelock) sets the libraries back. | Custom, in `OFTControls` |

The adapter sets the aggregate inbound cap in the upgrade transaction itself, through
`ProxyAdmin.upgradeAndCall` and `initializeAggregateInboundLimit` (`reinitializer(3)`, callable only by
the ProxyAdmin). An unset `PairwiseRateLimiter` entry has a limit of 0 and blocks, so a cap set later
would stop every inbound transfer between the upgrade and the owner's call. The ProxyAdmin owner on
Ethereum (10-day timelock) is not the adapter owner (48-hour timelock), so the owner cannot set it in
the same batch. The initializer reverts on a limit or window of 0. `UpgradeBatch.s.sol` takes the value
from `aggregateInboundLimit` and `aggregateInboundWindow` in `registry/oft-controls.json` and fails if
either is missing, empty or 0, if the window is longer than 30 days, or if the cap is below the largest
inbound lane limit. It prints the sum of the live inbound lane limits. When the cap is below that sum it
prints a note, because the cap can then stop a transfer that the lane's own limit would allow. The
policy holds 37,320 weETH per 4 hours. The lane limits summed to 37,110 weETH per 4 hours on 2026-12-23,
so on that day the cap was above every combination of lanes.

## Roles and who holds them

Role ids on the L2 token (Solady `EnumerableRoles`): `MINTER` 1, `PAUSER` 2 and `UNPAUSER` 3 exist
today. New: `BLACKLISTER` 4, `WHITELISTER` 5, `MESSAGE_OPERATOR` 6. The adapter uses OpenZeppelin
`AccessControl` roles named `keccak256("<NAME>_ROLE")` for the same names. Only the owner grants
roles on both contracts, as today. The owner revokes any role; `UNPAUSER` can also revoke `PAUSER`
with `revokePauser`, and nothing else.

`registry/oft-controls.json` holds the assignment below. Every role is a list, so it can have more than
one holder. The right-hand column is what the chains returned on 2026-12-23 (`roleHolders` on the Solady
chains, `hasRole` on the OpenZeppelin chains and Ethereum).

| Role | Holder after the upgrade | Today on-chain |
|------|--------------------------|----------------|
| `PAUSER` | The EOA `0x9AF1298993DC1f397973C62A5D47a284CF76844D` on every chain, and the same Safe as `UNPAUSER`. | The EOA only |
| `UNPAUSER` | Canonical Controller Safe `0x7a00657a…` on every L2. Operating Safe `0x2aCA7102…` on Ethereum. | Canonical on Base, Avalanche, Ink, Monad, Robinhood, Stable, Arc. A legacy Safe on OP (`0x764682c7…`), BNB (`0xD568c4D4…`), Linea (`0xe4ff196C…`), Unichain (`0xe54449CB…`), HyperEVM (`0xf27128a5…`) and Plasma (`0x8faD84C9…`). Operating Safe on Ethereum. |
| `MINTER` | Native-minting sync pool: Base `0xc38e046d…`, OP `0xC9475e18…`. None elsewhere. | Same |
| `BLACKLISTER`, `WHITELISTER` | The same Safe as `UNPAUSER`. The whitelist does nothing in Blacklist mode. | New |
| `MESSAGE_OPERATOR` | The same Safe as `UNPAUSER`. | New |
| Escrow (an address, not a role) | The same Safe as `UNPAUSER`. | New |

The 8 chains still on OpenZeppelin roles need every role granted again in the upgrade batch. On the six
legacy-Safe chains that batch grants `UNPAUSER` to the canonical Safe only, so the legacy Safe no longer
holds it.

Governance on-chain:

| Chain | ProxyAdmin owner | OFT owner and LayerZero delegate | Proposer, executor, canceller |
|-------|------------------|----------------------------------|-------------------------------|
| Ethereum | `0x9f26d4C9…`, 10 day delay | `0xcD425f44…`, 48 hour delay | Upgrade Safe `0xcdd57D11…` and operating Safe `0x2aCA7102…` |
| Every L2 | `0x851Dd540…`, 72 hour delay (Stable: `0xd2D4171A…`) | The same timelock | Canonical Safe `0x7a00657a…` |

On the L2s the ProxyAdmin and the OFT share a timelock, so the upgrade and the role grants go in one
batch, `upgrade`. Ethereum has three batches because its timelocks differ:

| Batch | Timelock | What it does | When |
|-------|----------|--------------|------|
| `options` | 48 hours | Raises the enforced delivery gas toward Monad | Any time, and first |
| `upgrade` | 10 days | Upgrades the adapter and sets the aggregate inbound cap | After the L2 batches have raised the gas toward Ethereum |
| `roles` | 48 hours | Grants the roles, sets the escrow, turns on Blacklist mode | Schedule it after `upgrade` executes |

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
- With every control off (Open mode, no credit redirect, no pause, no lane pause), `send`, `quoteSend`,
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
- Message operator calls. LayerZero's `OAppMessagingChannelBaseUpgradeable` needs
  the newer LayerZero OApp base, which these proxies do not run.
- `blockPathway` and the `BLOCKED_LIB` immutable. LayerZero has no module for an OApp to
  block its own lane. `BLOCKED_LIB` is a constructor argument, not a caller argument, because a
  registered library other than `BlockedMessageLib` could still verify messages under weaker
  settings. The constructor rejects address 0, which the endpoint reads as "use the default
  library".
- `revokePauser`, one function per contract. Solady `EnumerableRoles` has no role-admin mechanism and the
  adapter's `grantRole` and `revokeRole` are owner-only, so each contract gets one function that can
  only remove `PAUSER`.
- Aggregate inbound cap (one check plus a 7-line reinitializer). LayerZero's
  `RateLimiterBaseUpgradeable` cannot be inherited next to `PairwiseRateLimiter`: both declare
  structs named `RateLimit` and `RateLimitConfig`. Reusing `PairwiseRateLimiter` keeps it unchanged.
- The checks in `setAllowlistMode` and `setCreditRedirectConfig`. `setCreditRedirectConfig` keeps the
  LayerZero signature, which `ICreditRedirect` requires, and accepts only this contract as the allowlist.
- A transfer checks the sender and the recipient, not the spender. An address on the blacklist can
  still call `transferFrom` between two addresses that are not on it, if the owner of the tokens
  approved it. The owner stops that by setting the approval to 0.

Size (runtime bytes, optimizer runs 200, limit 24,576): the L2 token is 23,930 (646 to spare)
and the adapter 22,541 (2,035 to spare).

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
- The batches turn on Blacklist mode, so whoever holds `BLACKLISTER` can freeze any address from then
  on. Grant it to a Safe, not a key.
- A global pause on the L2 token also stops the sync pool's `mint`. A sync-pool deposit on Base or
  OP reverts while the bridge is paused.
- `setAllowlistMode` reverts for Blacklist or Whitelist until `setCreditRedirectConfig` sets an
  escrow. The config's allowlist must be the OFT's own address.
- A message to address zero that is stuck in the endpoint today can be executed by anyone after the
  upgrade. It credits nobody. The tokens stay burned on the source L2, or locked in the adapter when
  they were sent from Ethereum, and the adapter then holds more weETH than the L2s can redeem.
- `MESSAGE_OPERATOR` can drop a verified packet with `clear` or `burn`. The tokens of a dropped
  inbound packet are never credited on this chain, and on the source chain they stay burned or
  locked. Grant it to a Safe.
- `blockPathway` stops new packets, not ones already verified. A packet verified before the block
  can still execute. Pause the lane (or the bridge) as well to hold those; they deliver after the
  unpause. Outbound, `quoteSend` and `send` revert on the blocked lane.
- `blockPathway` changes only the side that is not blocked yet, so calling it on a lane that is already
  blocked, or blocked on one side, succeeds.
- `setLanePaused` does nothing when the lane is already in that state. One repeated lane does not revert a
  prepared batch.
- Unblocking takes the delegate's timelock: 48 hours on Ethereum, 72 hours on the L2s. The batch
  calls `endpoint.setSendLibrary` and `endpoint.setReceiveLibrary` with the lane's previous
  libraries (grace period 0).
- A revoked pauser keeps every other role it holds. The owner grants `PAUSER` again through the
  timelock.

## Delivery gas

The source chain fixes how much gas LayerZero's executor gives a delivery on the destination. The upgraded
contracts need more than the old ones, because each delivery also reads the allowlist and the escrow.
`registry/policy.json` holds the amount per destination in `lzReceiveGas`:

| Destination | Gas enforced on every chain that sends to it |
|-------------|----------------------------------------------|
| Ethereum | 250,000 |
| Monad | 275,000 |
| Every other chain | 170,000 |

These are the smallest `lzReceive` gas amounts that deliver, measured on forks in Blacklist mode with cold
storage. "Compose" is a transfer that also carries a 256-byte message for the recipient. The first
delivery on a lane after the upgrade costs more on some chains because it fills empty rate limit slots.

| Destination | Delivery | New recipient | Blocked recipient, empty escrow | New recipient, compose | Blocked recipient, compose |
|-------------|----------|---------------|---------------------------------|------------------------|----------------------------|
| Ethereum | First | 146,749 | 150,835 | 180,377 | 184,462 |
| Ethereum | Later | 125,613 | 129,698 | 159,241 | 163,327 |
| Monad | Any | 167,116 | 169,187 | 206,603 | 208,676 |
| Arc | First | 122,416 | 126,560 | 156,104 | 160,188 |
| Arc | Later | 84,999 | 88,966 | 118,449 | 122,534 |
| BNB | First | 105,366 | 109,451 | 138,993 | 143,078 |
| BNB | Later | 84,999 | 88,966 | 118,449 | 122,534 |
| Base | First | 87,782 | 91,808 | 121,350 | 125,436 |
| Base | Later | 84,999 | 88,966 | 118,449 | 122,534 |

The other nine upgraded L2s need the same gas as Base or up to 236 less. The first delivery on Ethereum
moves by a few hundred gas between blocks.

`UpgradeBatch.s.sol` raises the enforced gas on every lane that is below the policy. It never lowers it. The
source chains must raise the gas toward a chain before that chain runs the new code, so the order in
[Rollout](#rollout) matters. Blast, Mode, zkSync, Swell, Morph and Scroll take no upgrade and stay at
170,000 toward Ethereum. A plain transfer from them fits. A 256-byte compose does not, unless the sender
adds gas in the extra options. The script prints a note for each lane like this. A delivery that runs out
of gas stays in the endpoint, and anyone can execute it again with more gas.

## Scripts

Each script reads the chain from `registry/chains.json` through `TARGET_CHAIN`, and the wanted roles,
escrow, mode and cap from `registry/oft-controls.json`. Pass `--disable-block-gas-limit` to all of them
except `DeployImpl.s.sol`. HyperEVM needs it, and it does no harm elsewhere.

1. `scripts/oft-controls/DeployImpl.s.sol` deploys the implementation with CREATE2 through the CreateX
   factory. The address depends on the code. The code holds the chain's endpoint and `BLOCKED_LIB`, so
   chains that share both share the address, and any change to the contracts gives a new one. The script
   skips a chain that already has it. It compares the code hash with a local build, and it checks that
   `BLOCKED_LIB` is the endpoint's own `blockedLibrary()`, the `BlockedMessageLib` the endpoint deployed
   and registered in its constructor.

   ```bash
   TARGET_CHAIN=base forge script scripts/oft-controls/DeployImpl.s.sol --rpc-url <rpc> --broadcast
   ```

2. `scripts/oft-controls/UpgradeBatch.s.sol` builds the timelock batches from live state. It runs them
   through the timelocks on the fork, checks the result, and only then writes the Safe bundles to
   `output/oft-controls/<chain>-<batch>-{schedule,execute}.json`. It deletes the bundles of an earlier run
   first, so a failed run leaves none. `OFT_CONTROLS_OUT` changes the folder.

   ```bash
   TARGET_CHAIN=base OFT_CONTROLS_IMPL=0x... forge script scripts/oft-controls/UpgradeBatch.s.sol \
     --rpc-url <rpc> --disable-block-gas-limit
   ```

   It stops when:
   - the implementation's code hash differs from a local build, or the proxy already runs it,
   - the registry ProxyAdmin, timelock, endpoint or `BLOCKED_LIB` differs from the live chain,
   - the policy names no `pauser` or no `unpauser`,
   - a `messageOperator` or the escrow has no code, or the escrow is the OFT or the locked token,
   - the mode is Whitelist, because the batch would turn it on with an empty list,
   - a live peer is not an OFT in the registry,
   - one side of a lane may send more than the other side accepts, or a lane's window is 0 or over 30 days,
   - an L2 minter is live but missing from the policy, or in the policy but not live,
   - on Ethereum, the aggregate cap fails the checks described under [What changes](#what-changes).

   It grants a role only when the holder will not hold it after the upgrade. The proposer and executor are
   the first addresses in the policy that hold those roles on the timelock.

   The lane check reads the other side of each lane from `WEETH_RPC_<chain>`, or from the registry RPC. If a
   chain has no working RPC, name it in `OFT_CONTROLS_UNCHECKED_LANES=blast,morph`. The script then prints
   `NOT CHECKED` for that lane, and you compare its limits by hand.

3. `scripts/oft-controls/CheckUpgrade.s.sol` checks a live chain after its batches have executed. It
   compares the code hash, owners, delegate, every role holder, the mode, the escrow, the aggregate cap,
   pauses, peers and enforced gas with the registry. It prints `OK` or `FAIL` per check and exits with an
   error on any `FAIL`. On Ethereum, run it after the `roles` batch.

   ```bash
   TARGET_CHAIN=base forge script scripts/oft-controls/CheckUpgrade.s.sol --rpc-url <rpc> --disable-block-gas-limit
   ```

4. `scripts/oft-controls/cut-off-chain.sh` writes the transactions that cut one chain off. See
   [Cut one chain off](#cut-one-chain-off).

5. `tools/anvil-oft-controls.sh` rehearses the rollout on two anvil forks, Ethereum and Base. It needs RPCs
   that serve historical state. Set `ETH_RPC` and `BASE_RPC`, and `WEETH_RPC_<chain>` for the chains on
   the other side of their lanes, or name those chains in `OFT_CONTROLS_UNCHECKED_LANES`. Without `ETH_RPC`
   and `BASE_RPC` it uses the Tenderly gateways. Its files go to `cache/oft-controls-rehearsal`.

   ```bash
   tools/anvil-oft-controls.sh
   ```

   It deploys the implementations, builds the bundles, schedules them as the real proposers, waits out the
   real delays and executes them. `CheckUpgrade.s.sol` then has to pass on both forks. It sends real
   messages both ways, relays each packet through the destination endpoint, and uses each control on them.
   Last, it runs `cut-off-chain.sh` on Base and sends the files it wrote.

## Cut one chain off

Use this when one chain must stop exchanging weETH with every other chain, for example because the chain
itself or its bridge contract can no longer be trusted. `<eid>` is that chain's LayerZero endpoint id,
`L2_EID` in `registry/chains.json` (30101 for Ethereum).

Prepare the transactions. The script reads live state, simulates each call from its real sender and
writes files. It sends nothing.

```bash
COMPROMISED_EID=<eid> scripts/oft-controls/cut-off-chain.sh          # every chain in the registry
COMPROMISED_EID=<eid> scripts/oft-controls/cut-off-chain.sh base op  # only these chains
```

Set `WEETH_RPC_<chain>` for each chain. Without it the script uses the registry RPC. The files go to
`output/cut-off/<eid>/`. The summary puts each chain in one of three groups:

- `ready to cut off`: the files for steps 1 and 2 are written.
- `nothing to do`: the chain has no live lane to `<eid>`, or it is the chain being cut off.
- `NOT CUT OFF`: the script failed, a grace period from step 2 is still open, or the chain does not run these
  controls yet. In the last case the only files are `<chain>-1-pause-whole-bridge-*.json`, which stop every
  lane of that chain.

The script exits with an error when any chain is `NOT CUT OFF`, or when no chain has a lane to `<eid>`.

Send the transactions in this order:

1. Pause the lane on every chain: `<chain>-1-pause-lane-eoa.json` or `<chain>-1-pause-lane-safe.json`. One
   `PAUSER` is enough, and the EOA is faster than the Safe. The script warns when the EOA has too little gas
   on a chain. Do this first, because it also holds messages that LayerZero has already verified.
2. Block the libraries on every chain: `<chain>-2-block-libraries-safe.json`, signed by the `UNPAUSER` Safe.
   LayerZero then verifies nothing new on the lane, even if someone unpauses it.

   If the receive side was already on `BLOCKED_LIB`, the previous library can still verify until its grace
   period ends. The script finds this and prints `STEP 2b`. Only the LayerZero delegate can end the period
   early. When the delegate is a Safe, sign `<chain>-2-end-grace-period-safe.json`. When it is a timelock, the
   script reports the chain as `NOT CUT OFF` and prints the call and the sender for you to schedule. The files
   for steps 1 and 2 are still written. Send them first, because the lane pause holds any message that arrives
   in the meantime.
3. Later, when the decision is final, close the lane with `setPeer(<eid>, 0)` through the owner timelock: 48
   hours on Ethereum, 72 hours on the L2s. The script does not write this batch.

Check each chain after steps 1 and 2 by running the script again. It prints `STEP 1 SKIP` and `STEP 2 SKIP`
for a chain that is done.

What this does not cover:

- The weETH contract on the chain being cut off. The files change only the other chains.
- Tokens that were already delivered from `<eid>`. The `BLACKLISTER` can freeze the addresses that hold
  them.
- Native minting on Base and OP. A lane pause does not stop the sync pool. `pauseBridge` on the upgraded L2
  token stops it, together with every lane of that chain. On a chain that is not upgraded, `pauseBridge`
  does not stop minting, and the sync pool's rate limiter has its own `pauseContract()`.
- Other tokens and apps on LayerZero. The files change only the weETH OFT.
- Chains missing from `registry/chains.json`.

To undo it:

1. The owner timelock, as LayerZero delegate, calls `setSendLibrary` and `setReceiveLibrary` on the endpoint
   with the lane's previous libraries and a grace period of 0. This takes 48 hours on Ethereum and 72 hours
   on the L2s. `SEND_302` and `RECEIVE_302` in the registry hold the libraries.
2. If step 3 ran, the owner timelock sets the peer back with `setPeer`. Put it in the same batch.
3. The `UNPAUSER` Safe calls `setLanePaused(<eid>, false)`. Messages that were verified before the block
   deliver after this, so clear the ones you do not want with `MESSAGE_OPERATOR` first.

## Test

Unit tests, no network:

```bash
forge test --match-path 'test/OFTControls{L2,Adapter,Attacks,Scripts}.t.sol'
forge test --match-path 'test/{CutOffChain,DeployScriptChecks}.t.sol'
node --test "tools/*.test.mjs"
```

Fork tests deploy with `DeployImpl.s.sol`, run `UpgradeBatch.s.sol` on each live chain and push its
bundles through the real timelocks: the proposer Safe schedules, an execute one second early reverts, and
the executor runs it after the real delay. Right after the upgrade step they check that every read from
before is unchanged and that a small inbound transfer delivers from every registry chain with a peer and
a nonzero inbound limit. Then `CheckUpgrade.s.sol` has to pass, the policy holders use each control, two
lanes together trip a lowered aggregate cap on Ethereum, and the message operator calls act on packets
verified on the live endpoint. Last, `UNPAUSER` revokes the pausers and blocks the test lane, another
lane still sends and receives, and the delegate restores the blocked lane. Run one chain at a time:

```bash
forge test --match-path test/OFTControlsUpgradeFork.t.sol --match-test 'test_Fork_base\(' \
  --disable-block-gas-limit --threads 1
```

`test/DeliveryGasFork.t.sol` measures the delivery gas above. It fails when a delivery on a used lane needs
more than 80% of the policy value, or when the first delivery after the upgrade does not fit in all of it:

```bash
forge test --match-path test/DeliveryGasFork.t.sol --match-test 'test_Fork_base\(' \
  --isolate --disable-block-gas-limit -vv
```

Both read `WEETH_RPC_<chain>` when set and the registry RPC otherwise. Add `--network monad` for Monad.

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

This PR changes contracts, scripts and tests. The rollout is separate. Before the first batch:

1. Audit the implementation. Owner: ether.fi security.
2. Every live peer must be an OFT in `registry/chains.json`. `UpgradeBatch.s.sol` stops on any other peer and
   prints its endpoint id. Add that chain to the registry, or have the owner timelock close the lane with
   `setPeer(<eid>, 0)`. Owner: ether.fi protocol team.
3. Deploy the implementation on each chain with `DeployImpl.s.sol`. Owner: deployer.

Then schedule and execute the batches in this order. For each one, run `UpgradeBatch.s.sol` from live state and
propose the schedule bundle. Owner: the proposer Safe for that timelock.

1. Ethereum `options` and Base `upgrade`.
2. Every other L2 `upgrade` except Monad. These batches also raise the gas toward Ethereum and Monad.
3. Monad `upgrade`, after every chain with a lane to Monad enforces the new gas.
4. Ethereum `upgrade`, after every upgraded L2 enforces the new gas toward Ethereum.
5. Ethereum `roles`, scheduled after step 4 executes.

After each batch executes:

1. Run `CheckUpgrade.s.sol` on that chain. On Ethereum, run it after `roles`.
2. Set the chain's `OFT_IMPL` in `registry/chains.json` to the new implementation.

A chain is done when `CheckUpgrade.s.sol` prints no `FAIL` row for it and the registry holds its new `OFT_IMPL`.
