// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Vm} from "forge-std/Vm.sol";

interface IControllerSafe {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
    function getModulesPaginated(address start, uint256 pageSize)
        external
        view
        returns (address[] memory array, address next);
}

/**
 * @dev Checks the Safe that will control a new chain's timelock. The Safe 1.3.0 factory creates a proxy even when
 * the singleton has no code yet. `setup` then does nothing, and whoever deploys the singleton later can call
 * `setup` first and own the canonical address. Code at that address therefore proves nothing about its owners.
 */
abstract contract ControllerSafeCheck {
    Vm private constant _vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant SAFE_SINGLETON = 0xfb1bffC9d739B8D520DaF37dF666da4C687191EA;
    address internal constant SAFE_FALLBACK_HANDLER = 0x017062a1dE2FE6b99BE3d9d37841FeD19F573804;
    address private constant SENTINEL_MODULES = address(1);
    // keccak256("guard_manager.guard.address")
    bytes32 private constant GUARD_SLOT = 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
    // keccak256("fallback_manager.handler.address")
    bytes32 private constant FALLBACK_HANDLER_SLOT = 0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;

    /// @dev Reverts unless `safe` is a set-up Safe with the policy's owners and no module, guard or foreign handler.
    function _requireControllerSafe(address safe) internal view {
        _requireSafeLibraries();
        require(safe.code.length > 0, "Controller Safe: not deployed");
        require(_slotAddress(safe, bytes32(0)) == SAFE_SINGLETON, "Controller Safe: wrong singleton");
        require(_slotAddress(safe, GUARD_SLOT) == address(0), "Controller Safe: has a guard");
        require(
            _slotAddress(safe, FALLBACK_HANDLER_SLOT) == SAFE_FALLBACK_HANDLER,
            "Controller Safe: wrong fallback handler"
        );
        (address[] memory modules,) = IControllerSafe(safe).getModulesPaginated(SENTINEL_MODULES, 1);
        require(modules.length == 0, "Controller Safe: has a module");

        require(
            _matchesPolicy(safe, "initial") || _matchesPolicy(safe, "final"),
            "Controller Safe: owners or threshold differ from registry/policy.json"
        );
    }

    function _requireSafeLibraries() internal view {
        require(SAFE_SINGLETON.code.length > 0, "Safe 1.3.0 singleton not deployed on this chain");
        require(SAFE_FALLBACK_HANDLER.code.length > 0, "Safe 1.3.0 fallback handler not deployed on this chain");
    }

    function _matchesPolicy(address safe, string memory stage) private view returns (bool) {
        string memory policy = _vm.readFile("registry/policy.json");
        string memory base = string.concat(".controllerSafe.", stage);
        uint256 threshold = _vm.parseJsonUint(policy, string.concat(base, "Threshold"));
        address[] memory expected = _vm.parseJsonAddressArray(policy, string.concat(base, "Owners"));
        address[] memory actual = IControllerSafe(safe).getOwners();

        if (IControllerSafe(safe).getThreshold() != threshold || actual.length != expected.length) return false;
        // The Safe never lists an owner twice, so equal length plus full membership means equal sets.
        for (uint256 i = 0; i < actual.length; i++) {
            if (!_contains(expected, actual[i])) return false;
        }
        return true;
    }

    function _contains(address[] memory list, address item) private pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == item) return true;
        }
        return false;
    }

    function _slotAddress(address target, bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(_vm.load(target, slot))));
    }
}
