// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {EtherFiTimelock} from "../contracts/EtherFiTimelock.sol";
import {EtherfiOFTAdapterUpgradeable} from "../contracts/EtherFiOFTAdapterUpgradeable.sol";
import {EtherfiOFTUpgradeable} from "../contracts/EtherfiOFTUpgradeable.sol";
import {DeployUpgradeableOFTAdapter} from "../scripts/adapter-migration/01_DeployUpgradeableAdapter.s.sol";
import {OFTCodeCheck} from "../scripts/oft-deployment/OFTCodeCheck.sol";
import {DeliveryGas} from "../utils/DeliveryGas.sol";
import {L2Constants} from "../utils/L2Constants.sol";
import {LayerZeroHelpers} from "../utils/LayerZeroHelpers.sol";
import {OFTEndpointMock} from "./mock/OFTEndpointMock.sol";
import {TestWeETH} from "./OFTControlsAdapter.t.sol";

contract AdapterScriptHarness is DeployUpgradeableOFTAdapter {
    function setAggregateInboundLimit(EtherfiOFTAdapterUpgradeable adapter) external {
        _setAggregateInboundLimit(adapter);
    }
}

/// @dev Puts the local builds at the addresses the deployment script predicts, as a finished deployment would.
contract CodeCheckHarness is OFTCodeCheck {
    constructor(address endpoint, address blockedLib) {
        DEPLOYMENT_LZ_ENDPOINT = endpoint;
        DEPLOYMENT_BLOCKED_LIB = blockedLib;
    }

    function deployedCode() external returns (address[4] memory at, bytes[4] memory code) {
        address impl = address(new EtherfiOFTUpgradeable(DEPLOYMENT_LZ_ENDPOINT, DEPLOYMENT_BLOCKED_LIB));
        address proxy = address(new TransparentUpgradeableProxy(impl, DEPLOYER_ADDRESS, ""));
        address admin = _slotAddress(proxy, ADMIN_SLOT);
        address[] memory controller = new address[](1);
        controller[0] = DEPLOYMENT_CONTRACT_CONTROLLER;
        at = [DEPLOYMENT_OFT_IMPL, DEPLOYMENT_OFT, DEPLOYMENT_PROXY_ADMIN_CONTRACT, L2_TIMELOCK];
        code[0] = impl.code;
        (code[1],) = _replaceAddress(proxy.code, admin, DEPLOYMENT_PROXY_ADMIN_CONTRACT);
        code[2] = admin.code;
        code[3] = address(new EtherFiTimelock(3 days, controller, controller, address(0))).code;
    }

    function slots() external pure returns (bytes32 implementation, bytes32 admin) {
        return (IMPLEMENTATION_SLOT, ADMIN_SLOT);
    }

    function requireDeployedCode() external {
        _requireDeployedCode();
    }
}

contract DeployScriptChecksTest is Test, L2Constants {
    function test_expectedUln_sortsTheDvnsOfEveryChain() public view {
        _assertSorted(SCROLL.LZ_DVN);
        _assertSorted(BERA.LZ_DVN);
        for (uint256 i = 0; i < L2s.length; i++) {
            _assertSorted(L2s[i].LZ_DVN);
        }
    }

    /// @dev Both lists are unsorted in L2Constants, so the test above fails without the sort.
    function test_scrollAndBeraConstantsAreUnsorted() public view {
        assertFalse(_isSorted(SCROLL.LZ_DVN), "Scroll");
        assertFalse(_isSorted(BERA.LZ_DVN), "Bera");
    }

    function _assertSorted(address[4] memory dvns) internal pure {
        UlnConfig memory uln = abi.decode(LayerZeroHelpers._getExpectedUln4(dvns), (UlnConfig));
        assertEq(uln.requiredDVNs.length, 4, "count");
        for (uint256 i = 0; i < 4; i++) {
            if (i > 0) assertLt(uint160(uln.requiredDVNs[i - 1]), uint160(uln.requiredDVNs[i]), "order");
            bool found;
            for (uint256 j = 0; j < 4; j++) {
                found = found || uln.requiredDVNs[j] == dvns[i];
            }
            assertTrue(found, "a DVN is missing");
        }
    }

    function _isSorted(address[4] memory dvns) internal pure returns (bool) {
        return dvns[0] < dvns[1] && dvns[1] < dvns[2] && dvns[2] < dvns[3];
    }

    function test_deliveryGas_followsTheDestination() public view {
        assertEq(DeliveryGas.options(30101), hex"0003010011010000000000000000000000000003d090", "Ethereum");
        assertEq(DeliveryGas.options(30390), hex"00030100110100000000000000000000000000043238", "Monad");
        assertEq(DeliveryGas.options(30184), hex"00030100110100000000000000000000000000029810", "Base");
        assertEq(DeliveryGas.options(39999), hex"00030100110100000000000000000000000000029810", "unlisted chain");
    }

    function test_adapterMigration_setsTheAggregateInboundLimit() public {
        AdapterScriptHarness script = new AdapterScriptHarness();
        address endpoint = address(new OFTEndpointMock(30101));
        address impl = address(new EtherfiOFTAdapterUpgradeable(address(new TestWeETH()), endpoint, address(1)));
        bytes memory init = abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (address(script), address(script)));
        EtherfiOFTAdapterUpgradeable adapter =
            EtherfiOFTAdapterUpgradeable(address(new TransparentUpgradeableProxy(impl, address(this), init)));

        script.setAggregateInboundLimit(adapter);
        (,, uint256 limit, uint256 window) = adapter.inboundRateLimits(adapter.AGGREGATE_INBOUND_EID());
        assertEq(limit, 37_320 ether, "limit");
        assertEq(window, 4 hours, "window");
    }

    function test_codeCheck_acceptsOnlyTheLocalBuilds() public {
        CodeCheckHarness check = new CodeCheckHarness(address(new OFTEndpointMock(30416)), address(1));
        (address[4] memory at, bytes[4] memory code) = check.deployedCode();
        for (uint256 i = 0; i < 4; i++) {
            vm.etch(at[i], code[i]);
        }
        (bytes32 implementationSlot, bytes32 adminSlot) = check.slots();
        vm.store(at[1], implementationSlot, bytes32(uint256(uint160(at[0]))));
        vm.store(at[1], adminSlot, bytes32(uint256(uint160(at[2]))));
        check.requireDeployedCode();

        for (uint256 i = 0; i < 4; i++) {
            vm.etch(at[i], abi.encodePacked(code[i], hex"00"));
            vm.expectRevert();
            check.requireDeployedCode();
            vm.etch(at[i], code[i]);
        }

        vm.store(at[1], implementationSlot, bytes32(uint256(uint160(at[2]))));
        vm.expectRevert("implementation slot mismatch");
        check.requireDeployedCode();
    }
}
