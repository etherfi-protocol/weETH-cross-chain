// Rebuilds on-chain sets that have no getter (timelock role holders, OApp peers) from their events.

export const TOPICS = {
  roleGranted: "0x2f8788117e7eff1d82e926ec794901d17c78024a50270940304540a733656f0d",
  roleRevoked: "0xf6391f5c32d9c69d2a47ea670b442974b53935d1edc7fd64eb21e047a839171b",
  peerSet: "0x238399d427b947898edb290f5ff0f9109849b1c3ba196a42e35f00c50a54b98b",
};

const topicAddr = (topic) => "0x" + topic.slice(-40).toLowerCase();
const byPosition = (a, b) =>
  Number(BigInt(a.blockNumber) - BigInt(b.blockNumber)) || Number(BigInt(a.logIndex) - BigInt(b.logIndex));

/** @returns {Map<string, Set<string>>} role id -> addresses that hold it after the last log */
export function currentRoleHolders(logs) {
  const roles = new Map();
  for (const log of [...logs].sort(byPosition)) {
    const [topic, role, account] = log.topics;
    if (topic !== TOPICS.roleGranted && topic !== TOPICS.roleRevoked) continue;
    if (!roles.has(role)) roles.set(role, new Set());
    if (topic === TOPICS.roleGranted) roles.get(role).add(topicAddr(account));
    else roles.get(role).delete(topicAddr(account));
  }
  return roles;
}

/** @returns {Map<number, string>} eid -> non-zero bytes32 peer after the last log */
export function currentPeers(logs) {
  const peers = new Map();
  for (const log of [...logs].sort(byPosition)) {
    if (log.topics[0] !== TOPICS.peerSet) continue;
    const data = log.data.replace(/^0x/, "").toLowerCase();
    const eid = Number(BigInt("0x" + data.slice(0, 64)));
    const peer = "0x" + data.slice(64, 128);
    if (BigInt(peer) === 0n) peers.delete(eid);
    else peers.set(eid, peer);
  }
  return peers;
}

/**
 * Peers to expect on `chain`: its own peerEids and peerOfts, or every other registry OFT when it lists none.
 * @returns {Map<number, string>} eid -> OFT address
 */
export function expectedPeers(chain, registry) {
  if (chain.peerEids?.length) return new Map(chain.peerEids.map((eid, i) => [Number(eid), chain.peerOfts[i]]));
  const others = Object.values(registry).filter((other) => other.L2_EID && other.L2_EID !== chain.L2_EID);
  return new Map(others.map((other) => [Number(other.L2_EID), other.OFT]));
}

/** @returns {number[]} EIDs of live peers that are missing from `expected` or differ from it */
export function unexpectedPeers(peers, expected) {
  const toPeer = (address) => "0x" + address.replace(/^0x/, "").toLowerCase().padStart(64, "0");
  return [...peers].filter(([eid, peer]) => !expected.has(eid) || toPeer(expected.get(eid)) !== peer).map(([eid]) => eid);
}

/** First block at which `hasCodeAt(block)` is true, given that it is true at `latest`. */
export function firstBlockWithCode(hasCodeAt, latest) {
  let [without, withCode] = [-1, latest];
  while (withCode - without > 1) {
    const mid = Math.floor((without + withCode) / 2);
    if (hasCodeAt(mid)) withCode = mid;
    else without = mid;
  }
  return withCode;
}

/**
 * Reads [from, to] with `fetchLogs(from, to)`, which returns null when the RPC rejects the range. Halves a rejected
 * range and keeps the size that worked. Returns null when `maxCalls` runs out, so a caller never mistakes a partial
 * history for a full one.
 */
export function scanLogs(fetchLogs, from, to, {maxCalls = 400, firstRange = Infinity} = {}) {
  const logs = [];
  let size = Math.min(firstRange, to - from + 1);
  let calls = 0;
  for (let start = from; start <= to;) {
    if (calls++ >= maxCalls) return null;
    const end = Math.min(start + size - 1, to);
    const batch = fetchLogs(start, end);
    if (batch === null) {
      if (size === 1) return null;
      size = Math.max(1, Math.floor(size / 2));
      continue;
    }
    logs.push(...batch);
    start = end + 1;
  }
  return logs;
}
