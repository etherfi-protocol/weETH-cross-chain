#!/usr/bin/env bash
# Prepares the transactions that cut one chain off from every other weETH chain. Read-only: it never broadcasts.
#
#   COMPROMISED_EID=30184 scripts/oft-controls/cut-off-chain.sh            # every registry chain
#   COMPROMISED_EID=30184 scripts/oft-controls/cut-off-chain.sh base op    # only these chains
#
# Runs CutOffChain.s.sol once per chain, in parallel, on WEETH_RPC_<chain> or the registry RPC_URL. A chain that
# fails does not stop the others. The summary names it and the script exits 1. Files and one log per chain go to
# <CUT_OFF_OUT>/<COMPROMISED_EID>/ (default output/cut-off).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

COMPROMISED_EID="${COMPROMISED_EID:?set COMPROMISED_EID to the LayerZero endpoint id of the chain to cut off}"
export COMPROMISED_EID
export CUT_OFF_OUT="${CUT_OFF_OUT:-output/cut-off}"
FOLDER="$CUT_OFF_OUT/$COMPROMISED_EID"
SCRIPT="scripts/oft-controls/CutOffChain.s.sol"

rpc_for() {
  local name="WEETH_RPC_$1"
  if [ -n "${!name:-}" ]; then echo "${!name}"; else jq -r --arg c "$1" '.[$c].RPC_URL' registry/chains.json; fi
}

run_chain() { # chain
  local rpc out status=0 args=()
  rpc="$(rpc_for "$1")"
  # forge cannot fork zkSync, so the script reads that chain through eth_call instead
  [ "$1" = zksync ] || args=(--rpc-url "$rpc")
  out="$(TARGET_CHAIN="$1" forge script "$SCRIPT" "${args[@]}" --disable-block-gas-limit 2>&1)" || status=$?
  # an RPC URL can hold a key, so it stays out of the log
  printf '%s\n' "${out//"$rpc"/<rpc of $1>}" >"$FOLDER/$1.log"
  return "$status"
}

main() {
  local chains=("$@") pids=() ready=() nothing=() failed=() i chain
  if [ "${#chains[@]}" -eq 0 ]; then
    while IFS= read -r chain; do chains+=("$chain"); done < <(jq -r 'keys_unsorted[]' registry/chains.json)
  fi
  mkdir -p "$FOLDER"
  forge build "$SCRIPT" >/dev/null

  for chain in "${chains[@]}"; do
    run_chain "$chain" &
    pids+=("$!")
  done
  for i in "${!chains[@]}"; do
    chain="${chains[$i]}"
    if ! wait "${pids[$i]}"; then
      failed+=("$chain")
    elif grep -q 'RESULT READY' "$FOLDER/$chain.log"; then
      ready+=("$chain")
    else
      nothing+=("$chain")
    fi
    printf '\n==== %s\n' "$chain"
    grep -E '^ *(chain|RESULT|PAUSER|WARNING|NOTE|STEP|FALLBACK|This OFT|sender|to|data|wrote|simulated)|^Error' \
      "$FOLDER/$chain.log" || tail -n 5 "$FOLDER/$chain.log"
  done

  printf '\n==== summary for endpoint id %s\n' "$COMPROMISED_EID"
  printf 'ready to cut off: %s\n' "${ready[*]:-none}"
  printf 'nothing to do:    %s\n' "${nothing[*]:-none}"
  printf 'NOT CUT OFF:      %s\n' "${failed[*]:-none}"
  printf 'files and logs:   %s\n' "$FOLDER"
  if [ "${#failed[@]}" -ne 0 ]; then
    echo "INCOMPLETE: the chains above need the fallback transaction or a manual step"
    return 1
  fi
  if [ "${#ready[@]}" -eq 0 ]; then
    echo "NO CHAIN has a live lane to this endpoint id. Check COMPROMISED_EID."
    return 1
  fi
}

main "$@"
