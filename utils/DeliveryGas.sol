// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Vm} from "forge-std/Vm.sol";

/**
 * @notice The lzReceive gas every weETH OFT enforces on messages to a destination chain, from `lzReceiveGas` in
 * registry/policy.json. A chain listed there by name needs more than the default to deliver a transfer.
 */
library DeliveryGas {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function forDestination(uint32 eid) internal view returns (uint128) {
        string memory policy = vm.readFile("registry/policy.json");
        string memory chains = vm.readFile("registry/chains.json");
        string[] memory names = vm.parseJsonKeys(policy, ".lzReceiveGas");
        string memory match_ = "default";
        for (uint256 i = 0; i < names.length; i++) {
            if (keccak256(bytes(names[i])) == keccak256("default")) continue;
            if (vm.parseJsonUint(chains, string.concat(".", names[i], ".L2_EID")) == eid) match_ = names[i];
        }
        uint256 gasLimit = vm.parseJsonUint(policy, string.concat(".lzReceiveGas.", match_));
        require(gasLimit != 0 && gasLimit <= type(uint128).max, "registry/policy.json: bad lzReceiveGas");
        return uint128(gasLimit);
    }

    /// @notice Type 3 options holding one executor lzReceive option with that gas and no native value.
    function options(uint32 eid) internal view returns (bytes memory) {
        return encode(forDestination(eid));
    }

    function encode(uint128 gasLimit) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"000301001101", gasLimit);
    }

    /// @notice The gas in options written by `encode`. Empty options hold none. Any other shape reverts.
    function decode(bytes memory opts) internal pure returns (uint128 gasLimit) {
        if (opts.length == 0) return 0;
        if (opts.length == 22) {
            assembly {
                gasLimit := and(mload(add(opts, 22)), 0xffffffffffffffffffffffffffffffff)
            }
        }
        require(keccak256(opts) == keccak256(encode(gasLimit)), "enforced options are not one lzReceive option");
    }
}
