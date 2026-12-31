import {test} from "node:test";
import assert from "node:assert";
import {TOPICS, currentRoleHolders, currentPeers, expectedPeers, firstBlockWithCode, scanLogs, unexpectedPeers} from "./event-history.mjs";

const ROLE = "0x" + "11".repeat(32);
const A = "0x" + "aa".repeat(20);
const B = "0x" + "bb".repeat(20);
const word = (hex) => hex.replace(/^0x/, "").padStart(64, "0");
const at = (blockNumber, logIndex = 0) => ({
  blockNumber: "0x" + blockNumber.toString(16),
  logIndex: "0x" + logIndex.toString(16),
});
const roleLog = (topic, account, pos) => ({...pos, topics: [topic, ROLE, "0x" + word(account), "0x" + word(A)], data: "0x"});
const peerLog = (eid, peer, pos) => ({...pos, topics: [TOPICS.peerSet], data: "0x" + word(eid.toString(16)) + word(peer)});

test("role holders follow grants and revocations in chain order, not input order", () => {
  const holders = currentRoleHolders([
    roleLog(TOPICS.roleRevoked, A, at(20, 1)),
    roleLog(TOPICS.roleGranted, B, at(100)),
    roleLog(TOPICS.roleGranted, A, at(20, 0)),
  ]);
  assert.deepEqual([...holders.get(ROLE)], [B]);
});

test("a role granted again after a revocation counts as held", () => {
  const holders = currentRoleHolders([
    roleLog(TOPICS.roleGranted, A, at(1)),
    roleLog(TOPICS.roleRevoked, A, at(2)),
    roleLog(TOPICS.roleGranted, A, at(3)),
  ]);
  assert.deepEqual([...holders.get(ROLE)], [A]);
});

test("no logs means no holders", () => {
  assert.equal(currentRoleHolders([]).size, 0);
});

test("peers keep the last value and drop a zeroed one", () => {
  const peers = currentPeers([peerLog(30101, A, at(1)), peerLog(30184, A, at(1, 1)), peerLog(30101, B, at(2)), peerLog(30184, "0x0", at(3))]);
  assert.deepEqual([...peers], [[30101, "0x" + word(B)]]);
});

test("a chain without its own peer list expects every other registry OFT", () => {
  const registry = {one: {L2_EID: 1, OFT: A}, two: {L2_EID: "2", OFT: B}, three: {L2_EID: 3, OFT: A}};
  const expected = expectedPeers(registry.one, registry);
  assert.deepEqual([...expected], [[2, B], [3, A]]);
  const peers = new Map([[2, "0x" + word(B)], [3, "0x" + word(B)], [4, "0x" + word(A)]]);
  assert.deepEqual(unexpectedPeers(peers, expected), [3, 4]);
});

test("a chain with its own peer list expects only those peers", () => {
  const registry = {one: {L2_EID: 1, OFT: A, peerEids: [2], peerOfts: [B]}, two: {L2_EID: 2, OFT: B}, three: {L2_EID: 3, OFT: A}};
  const peers = new Map([[2, "0x" + word(B)], [3, "0x" + word(A)]]);
  assert.deepEqual(unexpectedPeers(peers, expectedPeers(registry.one, registry)), [3]);
});

test("firstBlockWithCode finds the deploy block, including block 0", () => {
  assert.equal(firstBlockWithCode((b) => b >= 137, 1000), 137);
  assert.equal(firstBlockWithCode(() => true, 1000), 0);
});

test("scanLogs halves a rejected range and still covers every block once", () => {
  const seen = [];
  const logs = scanLogs((from, to) => {
    if (to - from + 1 > 30) return null;
    for (let b = from; b <= to; b++) seen.push(b);
    return [from];
  }, 5, 204);
  assert.deepEqual(seen, Array.from({length: 200}, (_, i) => i + 5));
  assert.ok(logs.length > 1);
});

test("scanLogs returns null instead of a partial history", () => {
  assert.equal(scanLogs(() => null, 0, 100), null);
  assert.equal(scanLogs((from, to) => (to > from ? null : []), 0, 100, {maxCalls: 20}), null);
});

test("scanLogs starts at firstRange when the caller knows it", () => {
  const ranges = [];
  scanLogs((from, to) => (ranges.push(to - from + 1), []), 0, 99, {firstRange: 40});
  assert.deepEqual(ranges, [40, 40, 20]);
});
