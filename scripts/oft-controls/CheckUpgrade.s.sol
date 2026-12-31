// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {UpgradeChecks} from "./UpgradeChecks.sol";

/**
 * @notice Read-only check of one chain after its OFT controls batches have executed. Compares the live chain with
 * registry/chains.json, registry/oft-controls.json, registry/policy.json and a local build of the implementation:
 * code, owners, delegate, every role holder, allowlist mode, escrow, aggregate cap, pauses, peers and enforced gas.
 * Prints OK or FAIL per check and reverts when any check fails.
 *
 *   TARGET_CHAIN=base forge script scripts/oft-controls/CheckUpgrade.s.sol --rpc-url <rpc> --disable-block-gas-limit
 *
 * On Ethereum, run it after the roles batch, which is the last one.
 */
contract CheckUpgrade is UpgradeChecks {
    function run() external {
        check(vm.envString("TARGET_CHAIN"));
    }

    function check(string memory chain) public {
        _load(chain);
        require(_inRollout(), string.concat("registry/oft-controls.json does not list ", chain));
        require(_checkUpgraded() == 0, string.concat(chain, ": the upgrade does not match the registry, see FAIL rows"));
    }
}
