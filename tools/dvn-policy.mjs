// The ULN config each weETH pathway must hold, from registry/policy.json.

/** The optional DVNs of every receive config, and of a send config the policy does not list. */
export const NO_OPTIONAL_DVNS = Object.freeze({count: 0, threshold: 0, dvns: Object.freeze([])});

/** The optional DVNs on sends from the chain `sourceKey` to `destinationEid`, from `optionalSendDvns`. */
export function optionalSendDvns(policy, sourceKey, destinationEid) {
  const entry = policy.optionalSendDvns[sourceKey];
  if (!entry || !entry.eids.includes(Number(destinationEid))) return NO_OPTIONAL_DVNS;
  const {optionalDVNCount: count, optionalDVNThreshold: threshold, dvns} = entry;
  if (dvns.length !== count || !(threshold > 0 && threshold <= count))
    throw new Error(`registry/policy.json: bad optionalSendDvns for ${sourceKey}`);
  return {count, threshold, dvns};
}

/** The UlnConfig tuple, in the form `cast abi-encode` takes. */
export const ulnTuple = (policy, requiredDvns, optional) =>
  `(${policy.confirmations},${policy.requiredDVNCount},${optional.count},${optional.threshold},` +
  `[${requiredDvns.join(",")}],[${optional.dvns.join(",")}])`;
