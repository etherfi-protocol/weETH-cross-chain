// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

/**
 * @dev Forks a chain of registry/chains.json by its key. A test is skipped, with the reason, when the chain cannot be
 * forked from this run. A failed check never skips.
 */
abstract contract ChainFork is Test {
    /// @dev Blocks behind the head, so a reorg does not drop the forked block during a test
    uint256 private constant HEAD_DISTANCE = 3;

    /// @dev Live state, from WEETH_RPC_<chain> or else the registry RPC_URL.
    function _fork(string memory chain) internal {
        string memory registryRpc = vm.parseJsonString(vm.readFile("registry/chains.json"), _key(chain, "RPC_URL"));
        _select(chain, vm.envOr(string.concat("WEETH_RPC_", chain), registryRpc), 0);
    }

    /// @dev A past block. It needs WEETH_RPC_<chain>, because the public endpoints do not serve old state.
    function _forkAt(string memory chain, uint256 blockNumber) internal {
        string memory variable = string.concat("WEETH_RPC_", chain);
        string memory rpc = vm.envOr(variable, string(""));
        vm.skip(bytes(rpc).length == 0, string.concat("set ", variable, " to an RPC that serves past blocks"));
        _select(chain, rpc, blockNumber);
    }

    function _select(string memory chain, string memory rpc, uint256 blockNumber) private {
        uint256 head;
        try vm.rpc(rpc, "eth_blockNumber", "[]") returns (bytes memory number) {
            for (uint256 i = 0; i < number.length; i++) head = (head << 8) | uint8(number[i]);
        } catch {
            vm.skip(true, string.concat("the ", chain, " RPC does not answer"));
        }

        if (blockNumber == 0) blockNumber = head - HEAD_DISTANCE;
        (bool ok, bytes memory err) =
            address(vm).call(abi.encodeWithSignature("createSelectFork(string,uint256)", rpc, blockNumber));
        if (!ok) {
            // forge runs one kind of EVM at a time, and Monad has its own
            vm.skip(vm.contains(string(err), "EVM instantiated for"), string.concat(chain, " needs its own --network run"));
            assembly {
                revert(add(err, 32), mload(err))
            }
        }
        string memory chainId = vm.parseJsonString(vm.readFile("registry/chains.json"), _key(chain, "CHAIN_ID"));
        assertEq(vm.toString(block.chainid), chainId, string.concat(chain, ": the RPC serves another chain"));
    }

    function _key(string memory chain, string memory field) private pure returns (string memory) {
        return string.concat(".", chain, ".", field);
    }
}
