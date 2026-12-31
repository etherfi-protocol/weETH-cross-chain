// The enforced options every weETH OFT sets toward a destination. utils/DeliveryGas.sol is the Solidity version.

/** Gas for lzReceive on `eid`, from `lzReceiveGas` in registry/policy.json. */
export function deliveryGas(registry, policy, eid) {
  const named = Object.entries(registry).find(([, chain]) => Number(chain.L2_EID) === Number(eid))?.[0];
  const gas = policy.lzReceiveGas[named] ?? policy.lzReceiveGas.default;
  if (!Number.isSafeInteger(gas) || gas <= 0) throw new Error(`registry/policy.json: bad lzReceiveGas for EID ${eid}`);
  return gas;
}

/** Type 3 options holding one executor lzReceive option with that gas and no native value. */
export const enforcedOptions = (gas) => "0x000301001101" + gas.toString(16).padStart(32, "0");
