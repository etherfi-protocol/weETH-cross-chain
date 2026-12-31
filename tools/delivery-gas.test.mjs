import {test} from "node:test";
import assert from "node:assert";
import {readFileSync} from "node:fs";
import {deliveryGas, enforcedOptions} from "./delivery-gas.mjs";

const read = (file) => JSON.parse(readFileSync(new URL(`../registry/${file}`, import.meta.url), "utf8"));
const registry = read("chains.json");
const policy = read("policy.json");

test("a destination named in the policy gets its own gas, every other one the default", () => {
  assert.equal(deliveryGas(registry, policy, 30101), 250000);
  assert.equal(deliveryGas(registry, policy, "30390"), 275000);
  assert.equal(deliveryGas(registry, policy, 30184), 170000);
  assert.equal(deliveryGas(registry, policy, 39999), 170000);
});

test("options encode one lzReceive option", () => {
  assert.equal(enforcedOptions(170000), "0x00030100110100000000000000000000000000029810");
  assert.equal(enforcedOptions(1000000), "0x000301001101000000000000000000000000000f4240");
});

test("a missing or zero gas value stops the caller", () => {
  assert.throws(() => deliveryGas({}, {lzReceiveGas: {}}, 1), /bad lzReceiveGas/);
  assert.throws(() => deliveryGas({}, {lzReceiveGas: {default: 0}}, 1), /bad lzReceiveGas/);
});
