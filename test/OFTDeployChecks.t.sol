// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, stdJson} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ContractCodeChecker} from "../scripts/ContractCodeChecker.s.sol";
import {ControllerSafeCheck} from "../scripts/oft-deployment/ControllerSafeCheck.sol";

contract CheckHarness is ContractCodeChecker, ControllerSafeCheck {
    function requireControllerSafe(address safe) external view {
        _requireControllerSafe(safe);
    }

    function requireSafeLibraries() external view {
        _requireSafeLibraries();
    }

    function slotAddress(address target, bytes32 slot) external view returns (address) {
        return _slotAddress(target, slot);
    }
}

/// @dev Slot 0 holds the singleton, as in a Safe proxy.
contract MockSafe {
    address internal singleton;
    address[] internal owners;
    address[] internal modules;
    uint256 internal threshold;

    constructor(address _singleton, address[] memory _owners, uint256 _threshold) {
        singleton = _singleton;
        owners = _owners;
        threshold = _threshold;
    }

    function addModule(address module) external {
        modules.push(module);
    }

    function getOwners() external view returns (address[] memory) {
        return owners;
    }

    function getThreshold() external view returns (uint256) {
        return threshold;
    }

    function getModulesPaginated(address, uint256) external view returns (address[] memory, address) {
        return (modules, address(1));
    }
}

contract OFTDeployChecksTest is Test {
    using stdJson for string;

    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 constant GUARD_SLOT = keccak256("guard_manager.guard.address");
    bytes32 constant FALLBACK_HANDLER_SLOT = keccak256("fallback_manager.handler.address");
    address constant SINGLETON = 0xfb1bffC9d739B8D520DaF37dF666da4C687191EA;
    address constant FALLBACK_HANDLER = 0x017062a1dE2FE6b99BE3d9d37841FeD19F573804;

    CheckHarness check;
    address implementation;
    string policy;

    function setUp() public {
        check = new CheckHarness();
        implementation = address(new CheckHarness());
        policy = vm.readFile("registry/policy.json");
        vm.etch(SINGLETON, hex"00");
        vm.etch(FALLBACK_HANDLER, hex"00");
    }

    function _proxy(address owner) internal returns (address proxy, address admin) {
        proxy = address(new TransparentUpgradeableProxy(implementation, owner, ""));
        admin = check.slotAddress(proxy, ADMIN_SLOT);
    }

    function _safe(string memory stage) internal returns (MockSafe) {
        string memory base = string.concat(".controllerSafe.", stage);
        return _safe(
            SINGLETON,
            policy.readAddressArray(string.concat(base, "Owners")),
            policy.readUint(string.concat(base, "Threshold"))
        );
    }

    function _safe(address singleton, address[] memory owners, uint256 threshold) internal returns (MockSafe safe) {
        safe = new MockSafe(singleton, owners, threshold);
        vm.store(address(safe), FALLBACK_HANDLER_SLOT, bytes32(uint256(uint160(FALLBACK_HANDLER))));
    }

    function test_proxyCheck_acceptsSameCodeWithExpectedAdmin() public {
        (address deployed, address deployedAdmin) = _proxy(address(1));
        (address local, address localAdmin) = _proxy(address(2));
        check.verifyProxyByteCodeMatch(deployed, local, localAdmin, deployedAdmin);
    }

    function test_proxyCheck_rejectsHiddenImmutableAdmin() public {
        (address deployed, address hiddenAdmin) = _proxy(address(1));
        (address local, address localAdmin) = _proxy(address(2));
        address expectedAdmin = makeAddr("expected ProxyAdmin");
        assertTrue(hiddenAdmin != expectedAdmin);

        vm.store(deployed, ADMIN_SLOT, bytes32(uint256(uint160(expectedAdmin))));
        assertEq(check.slotAddress(deployed, ADMIN_SLOT), expectedAdmin, "the slot alone looks right");

        vm.expectRevert("Proxy bytecode or immutable admin mismatch");
        check.verifyProxyByteCodeMatch(deployed, local, localAdmin, expectedAdmin);
    }

    function test_fullMatch_revertsOnDifferentCode() public {
        (address deployed,) = _proxy(address(1));
        vm.expectRevert("Full bytecode mismatch");
        check.verifyFullMatch(deployed, address(check));
        check.verifyFullMatch(address(check), implementation);
    }

    function test_safeCheck_acceptsBothPolicyStages() public {
        check.requireControllerSafe(address(_safe("initial")));
        check.requireControllerSafe(address(_safe("final")));
    }

    function test_safeCheck_rejectsMissingSafeAndLibraries() public {
        vm.expectRevert("Controller Safe: not deployed");
        check.requireControllerSafe(makeAddr("empty"));

        vm.etch(FALLBACK_HANDLER, "");
        vm.expectRevert("Safe 1.3.0 fallback handler not deployed on this chain");
        check.requireSafeLibraries();

        vm.etch(SINGLETON, "");
        vm.expectRevert("Safe 1.3.0 singleton not deployed on this chain");
        check.requireSafeLibraries();
    }

    function test_safeCheck_rejectsWrongOwnersOrThreshold() public {
        address[] memory owners = policy.readAddressArray(".controllerSafe.initialOwners");
        uint256 threshold = policy.readUint(".controllerSafe.initialThreshold");
        bytes memory err = "Controller Safe: owners or threshold differ from registry/policy.json";

        MockSafe lowThreshold = _safe(SINGLETON, owners, 1);
        vm.expectRevert(err);
        check.requireControllerSafe(address(lowThreshold));

        owners[0] = makeAddr("attacker");
        MockSafe wrongOwner = _safe(SINGLETON, owners, threshold);
        vm.expectRevert(err);
        check.requireControllerSafe(address(wrongOwner));

        // What an unclaimed proxy looks like: the factory call succeeded but setup never ran.
        MockSafe notSetUp = _safe(SINGLETON, new address[](0), 0);
        vm.expectRevert(err);
        check.requireControllerSafe(address(notSetUp));
    }

    function test_safeCheck_rejectsModuleGuardHandlerAndSingleton() public {
        MockSafe safe = _safe("initial");
        safe.addModule(makeAddr("module"));
        vm.expectRevert("Controller Safe: has a module");
        check.requireControllerSafe(address(safe));

        safe = _safe("initial");
        vm.store(address(safe), GUARD_SLOT, bytes32(uint256(1)));
        vm.expectRevert("Controller Safe: has a guard");
        check.requireControllerSafe(address(safe));

        safe = _safe("initial");
        vm.store(address(safe), FALLBACK_HANDLER_SLOT, bytes32(uint256(1)));
        vm.expectRevert("Controller Safe: wrong fallback handler");
        check.requireControllerSafe(address(safe));

        safe = _safe("initial");
        vm.store(address(safe), bytes32(0), bytes32(uint256(1)));
        vm.expectRevert("Controller Safe: wrong singleton");
        check.requireControllerSafe(address(safe));
    }
}
