// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam, MessagingFee} from "@layerzerolabs/lz-evm-oapp-v2/contracts-upgradeable/oft/interfaces/IOFT.sol";

import {EtherfiOFTAdapterUpgradeable} from "../contracts/EtherFiOFTAdapterUpgradeable.sol";
import "../utils/L2Constants.sol";
import "../utils/LayerZeroHelpers.sol";
import {DeliveryGas} from "../utils/DeliveryGas.sol";
import {ChainFork} from "./base/ChainFork.sol";

interface IEndpointDelegates {
    function delegates(address oapp) external view returns (address);
}

/// @dev Live checks of the upgradeable adapter that replaced the first Ethereum adapter. Reads WEETH_RPC_ethereum, or
/// the registry RPC.
contract AdapterMigrationTest is ChainFork, L2Constants {
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function setUp() public {
        _fork("ethereum");
    }

    function test_UpgradeableOFTAdapter() public {
        ILayerZeroEndpointV2 endpoint = ILayerZeroEndpointV2(L1_ENDPOINT);
        EtherfiOFTAdapterUpgradeable adapter = EtherfiOFTAdapterUpgradeable(L1_OFT_ADAPTER);
        bytes memory uln = LayerZeroHelpers._getExpectedUln4(L1_DVN);

        for (uint256 i = 0; i < L2s.length; i++) {
            uint32 eid = L2s[i].L2_EID;
            assertTrue(adapter.isPeer(eid, LayerZeroHelpers._toBytes32(L2s[i].L2_OFT)), "peer");
            assertEq(adapter.enforcedOptions(eid, 1), DeliveryGas.options(eid), "send options");
            assertEq(adapter.enforcedOptions(eid, 2), DeliveryGas.options(eid), "send and call options");
            assertEq(endpoint.getConfig(L1_OFT_ADAPTER, L1_SEND_302, eid, 2), uln, "send DVNs");
            assertEq(endpoint.getConfig(L1_OFT_ADAPTER, L1_RECEIVE_302, eid, 2), uln, "receive DVNs");
            _send(adapter, eid, 1 ether);
        }
    }

    function test_TimelocksControlTheAdapter() public view {
        ProxyAdmin proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(L1_OFT_ADAPTER, ADMIN_SLOT)))));
        assertEq(address(proxyAdmin), L1_OFT_ADAPTER_PROXY_ADMIN, "ProxyAdmin");
        assertEq(proxyAdmin.owner(), L1_TIMELOCK, "ProxyAdmin owner");
        assertEq(EtherfiOFTAdapterUpgradeable(L1_OFT_ADAPTER).owner(), L1_OPERATING_TIMELOCK, "owner");
        assertEq(IEndpointDelegates(L1_ENDPOINT).delegates(L1_OFT_ADAPTER), L1_OPERATING_TIMELOCK, "delegate");
    }

    function _send(EtherfiOFTAdapterUpgradeable adapter, uint32 dstEid, uint256 amount) internal {
        address sender = vm.addr(1);
        deal(L1_WEETH, sender, amount);
        vm.prank(sender);
        IERC20(L1_WEETH).approve(address(adapter), amount);

        SendParam memory param = SendParam({
            dstEid: dstEid,
            to: LayerZeroHelpers._toBytes32(sender),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: "",
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = adapter.quoteSend(param, false);
        uint256 locked = IERC20(L1_WEETH).balanceOf(address(adapter));
        vm.deal(sender, fee.nativeFee);
        vm.prank(sender);
        adapter.send{value: fee.nativeFee}(param, fee, sender);
        assertEq(IERC20(L1_WEETH).balanceOf(address(adapter)), locked + amount, "weETH was not locked");
    }
}
