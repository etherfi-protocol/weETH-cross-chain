import {test} from "node:test";
import assert from "node:assert";
import {readFileSync} from "node:fs";
import {NO_OPTIONAL_DVNS, optionalSendDvns, ulnTuple} from "./dvn-policy.mjs";

const read = (file) => JSON.parse(readFileSync(new URL(`../registry/${file}`, import.meta.url), "utf8"));
const registry = read("chains.json");
const policy = read("policy.json");
const ETHERFI_DVN = "0x1186113D724BB345B7B2F6F315d0A87a007D6D61";
const BASE_LANES = ["ethereum", "bnb", "avax", "op", "linea", "unichain", "ink", "plasma", "monad", "robinhood", "arc"];

test("only the listed Base sends have an optional DVN", () => {
  for (const source of Object.keys(registry)) {
    for (const [destination, {L2_EID: eid}] of Object.entries(registry)) {
      const listed = source === "base" && BASE_LANES.includes(destination);
      assert.deepEqual(optionalSendDvns(policy, source, eid),
        listed ? {count: 1, threshold: 1, dvns: [ETHERFI_DVN]} : NO_OPTIONAL_DVNS, `${source} to ${destination}`);
    }
  }
  assert.equal(policy.optionalSendDvns.base.eids.length, BASE_LANES.length);
});

test("an optional DVN entry whose counts do not match its list stops the caller", () => {
  const withEntry = (entry) => ({optionalSendDvns: {base: {eids: [30101], ...entry}}});
  for (const entry of [
    {dvns: [], optionalDVNCount: 1, optionalDVNThreshold: 1},
    {dvns: [ETHERFI_DVN], optionalDVNCount: 1, optionalDVNThreshold: 0},
    {dvns: [ETHERFI_DVN], optionalDVNCount: 1, optionalDVNThreshold: 2},
  ]) assert.throws(() => optionalSendDvns(withEntry(entry), "base", 30101), /bad optionalSendDvns/);
});

test("the ULN tuple holds the required and optional sets", () => {
  assert.equal(ulnTuple(policy, ["0xa", "0xb"], NO_OPTIONAL_DVNS), "(45,4,0,0,[0xa,0xb],[])");
  assert.equal(ulnTuple(policy, ["0xa", "0xb"], optionalSendDvns(policy, "base", 30101)),
    `(45,4,1,1,[0xa,0xb],[${ETHERFI_DVN}])`);
});

test("registry chains with a listed retired DVN hold four other DVNs", () => {
  for (const [chain, retired] of Object.entries(policy.retiredDvns)) {
    const dvns = registry[chain].LZ_DVN.map((dvn) => dvn.toLowerCase());
    assert.equal(new Set(dvns).size, policy.requiredDVNCount, chain);
    assert.ok(!dvns.includes(retired.toLowerCase()), chain);
  }
});
