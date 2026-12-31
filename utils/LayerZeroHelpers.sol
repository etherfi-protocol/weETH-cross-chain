// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import { OptionsBuilder } from "@layerzerolabs/lz-evm-oapp-v2/contracts/oapp/libs/OptionsBuilder.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";

import "../contracts/PairwiseRateLimiter.sol";

import "./L2Constants.sol";

library LayerZeroHelpers {
    using OptionsBuilder for bytes;
    // TODO: move all layerzero helper functions here

    // Converts an address to bytes32
    function _toBytes32(address addr) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(addr)));
    }

    // Creates a RateLimiter.RateLimitConfig struct based on the inputs provided
    function _getRateLimitConfig(uint32 peerEid, uint256 limit, uint256 window) internal pure returns (PairwiseRateLimiter.RateLimitConfig memory) {
       return PairwiseRateLimiter.RateLimitConfig({ 
        peerEid: peerEid,
        limit: limit,
        window: window
       });
    }

    // Encodes a UlnConfig struct for the provided DVNs as bytes. This is how the DVN data is stored in the layerzero endpoint
    function _getExpectedUln(address lzDvn, address nethermindDvn) public pure returns (bytes memory) {
        address[] memory requiredDVNs = new address[](2);

        // The DVN arrays are sorted in ascending order (enforced by requires statements in the layerzero endpoint contract)
        if (lzDvn > nethermindDvn) {
            requiredDVNs[0] = nethermindDvn;
            requiredDVNs[1] = lzDvn;
        } else {
            requiredDVNs[0] = lzDvn;
            requiredDVNs[1] = nethermindDvn;
        }

        UlnConfig memory ulnConfig = UlnConfig({
            confirmations: 45,
            requiredDVNCount: 2,
            optionalDVNCount: 0,
            optionalDVNThreshold: 0,
            requiredDVNs: requiredDVNs,
            optionalDVNs: new address[](0)
        });

        return abi.encode(ulnConfig);
    }

    // Encodes a UlnConfig for a 4-of-4 DVN policy (confirmations=45).
    // Sorts a copy ascending first: the ULN reverts on an unsorted list, and the constants hold some lists unsorted.
    function _getExpectedUln4(address[4] memory dvns) internal pure returns (bytes memory) {
        address[] memory requiredDVNs = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            uint256 j = i;
            for (; j > 0 && requiredDVNs[j - 1] > dvns[i]; j--) {
                requiredDVNs[j] = requiredDVNs[j - 1];
            }
            requiredDVNs[j] = dvns[i];
        }

        UlnConfig memory ulnConfig = UlnConfig({
            confirmations: 45,
            requiredDVNCount: 4,
            optionalDVNCount: 0,
            optionalDVNThreshold: 0,
            requiredDVNs: requiredDVNs,
            optionalDVNs: new address[](0)
        });

        return abi.encode(ulnConfig);
    }

    // get a dead ULN (unreachable path)
    function _getDeadUln() public pure returns (bytes memory) {
        address[] memory requiredDVNs = new address[](1);
        requiredDVNs[0] = 0x000000000000000000000000000000000000dEaD;
        

        UlnConfig memory ulnConfig = UlnConfig({
            confirmations: 45,
            requiredDVNCount: 1,
            optionalDVNCount: 0,
            optionalDVNThreshold: 0,
            requiredDVNs: requiredDVNs,
            optionalDVNs: new address[](0)
        });

        return abi.encode(ulnConfig);
    }

    // Send or receive config for one lane: all four registry DVNs required, 45 confirmations
    function getDVNConfig(uint32 eid, address[4] memory lzDvn) internal pure returns (SetConfigParam[] memory) {
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam(eid, 2, _getExpectedUln4(lzDvn));

        return params;
    }

}
