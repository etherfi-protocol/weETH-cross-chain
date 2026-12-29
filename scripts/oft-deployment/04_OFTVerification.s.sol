// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {console2} from "forge-std/console2.sol";
import "forge-std/Test.sol";
import "../../contracts/EtherFiTimelock.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import "../../contracts/EtherfiOFTUpgradeable.sol";
import "../../utils/L2Constants.sol";
import "../../utils/LayerZeroHelpers.sol";
import "../ContractCodeChecker.s.sol";
import {ControllerSafeCheck} from "./ControllerSafeCheck.sol";

// Run it after the handoff and before any other chain peers with the new one. On a chain that already bridges, set
// ALREADY_LIVE=true, which skips only the zero supply check.
// forge script scripts/oft-deployment/04_OFTVerification.s.sol:verifyOFT --via-ir
contract verifyOFT is ContractCodeChecker, Script, L2Constants, Test, ControllerSafeCheck {
    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function run() public {
        vm.createSelectFork(DEPLOYMENT_RPC_URL);

        console2.log("#1. Verification of [OFT implementation] bytecode...");
        EtherfiOFTUpgradeable tmpOFT = new EtherfiOFTUpgradeable(DEPLOYMENT_LZ_ENDPOINT, DEPLOYMENT_BLOCKED_LIB);
        verifyContractByteCodeMatch(DEPLOYMENT_OFT_IMPL, address(tmpOFT));

        console2.log("#2. Verification of [OFT proxy] bytecode...");
        address INITIAL_OWNER = DEPLOYER_ADDRESS;
        TransparentUpgradeableProxy tmpProxy = new TransparentUpgradeableProxy(
            DEPLOYMENT_OFT_IMPL,
            INITIAL_OWNER,
            abi.encodeWithSelector(
            EtherfiOFTUpgradeable.initialize.selector, TOKEN_NAME, TOKEN_SYMBOL, DEPLOYER_ADDRESS)
        );
        address tmpAdmin = _slotAddress(address(tmpProxy), ADMIN_SLOT);
        verifyProxyByteCodeMatch(DEPLOYMENT_OFT, address(tmpProxy), tmpAdmin, DEPLOYMENT_PROXY_ADMIN_CONTRACT);
        verifyFullMatch(DEPLOYMENT_PROXY_ADMIN_CONTRACT, tmpAdmin);
        assertEq(_slotAddress(DEPLOYMENT_OFT, IMPLEMENTATION_SLOT), DEPLOYMENT_OFT_IMPL, "implementation slot mismatch");

        // below the expected roles are verified; see notion for documentation on expected roles
        // https://www.notion.so/etherfi/weETH-Cross-Chain-L2-Roles-11ab09527c4380148ed5ec6a4f869677
        console2.log("#3. Asserting all roles are correct..\n");

        EtherfiOFTUpgradeable oft = EtherfiOFTUpgradeable(DEPLOYMENT_OFT);
        LZEndpoint endpoint = LZEndpoint(DEPLOYMENT_LZ_ENDPOINT);

        // verify the proxy admin is the correct address:
        assertEq(_slotAddress(DEPLOYMENT_OFT, ADMIN_SLOT), DEPLOYMENT_PROXY_ADMIN_CONTRACT);

        assertEq(ProxyAdmin(DEPLOYMENT_PROXY_ADMIN_CONTRACT).owner(), L2_TIMELOCK);

        assertEq(oft.owner(), L2_TIMELOCK);

        assertEq(oft.roleHolders(oft.PAUSER_ROLE()).length, 1);
        assertEq(oft.roleHolders(oft.PAUSER_ROLE())[0], PAUSER_EOA);

        assertEq(oft.roleHolders(oft.UNPAUSER_ROLE()).length, 1);
        assertEq(oft.roleHolders(oft.UNPAUSER_ROLE())[0], DEPLOYMENT_CONTRACT_CONTROLLER);

        // The deployer owned the OFT until the handoff, so it could have made itself a minter or minted already.
        assertEq(oft.roleHolders(oft.MINTER_ROLE()).length, 0, "a new OFT must have no minter");
        if (!vm.envOr("ALREADY_LIVE", false)) {
            assertEq(oft.totalSupply(), 0, "a new OFT must have no supply (set ALREADY_LIVE=true on a live chain)");
        }

        // LZ delegate is the timelock (DVN/library/enforced-options config is timelock-gated)
        assertEq(endpoint.delegates(DEPLOYMENT_OFT), L2_TIMELOCK);

        console2.log("All roles are correct!\n");

        console2.log("#4. verify timelock bytecode and roles..\n");
        address[] memory controller = new address[](1);
        controller[0] = DEPLOYMENT_CONTRACT_CONTROLLER;
        EtherFiTimelock timelockTest = new EtherFiTimelock(3 days, controller, controller, address(0));
        verifyFullMatch(L2_TIMELOCK, address(timelockTest));
        _verifyTimelock(EtherFiTimelock(payable(L2_TIMELOCK)));

        console2.log("All roles are correct!\n");

        console2.log("#5. Verifying the controller Safe..\n");
        _requireControllerSafe(DEPLOYMENT_CONTRACT_CONTROLLER);

        // #6. New-policy security-config verification.
        // Only runs when the registry provides an explicit peer allow-list (peerEids length > 0).
        // Verifies: peers, pinned libraries, 4-of-4 DVNs @ 45 confirmations on send+receive lib, enforced options (170k gas),
        // and per-pathway inbound/outbound rate limits — all sourced from the registry.
        if (DEPLOYMENT_PEER_EIDS.length > 0) {
            console2.log("#6. Verifying new-policy security config (4-of-4 DVNs, per-pathway limits)..\n");

            address[4] memory dvns = DEPLOYMENT_DVNS;
            bytes memory expectedUln = LayerZeroHelpers._getExpectedUln4(dvns);
            bytes memory expectedOptions = hex"00030100110100000000000000000000000000029810";
            ILayerZeroEndpointV2 lzEndpoint = ILayerZeroEndpointV2(DEPLOYMENT_LZ_ENDPOINT);

            for (uint256 i = 0; i < DEPLOYMENT_PEER_EIDS.length; i++) {
                uint32 peerEid = DEPLOYMENT_PEER_EIDS[i];

                assertEq(oft.peers(peerEid), LayerZeroHelpers._toBytes32(DEPLOYMENT_PEER_OFTS[i]), "peer mismatch");
                _verifyPinnedLibraries(lzEndpoint, peerEid);

                // ULN config — send lib (requiredDVNCount=4, confirmations=45)
                assertEq(
                    lzEndpoint.getConfig(DEPLOYMENT_OFT, DEPLOYMENT_SEND_LIB_302, peerEid, 2),
                    expectedUln,
                    "SEND ULN config mismatch"
                );
                // ULN config — receive lib
                assertEq(
                    lzEndpoint.getConfig(DEPLOYMENT_OFT, DEPLOYMENT_RECEIVE_LIB_302, peerEid, 2),
                    expectedUln,
                    "RECEIVE ULN config mismatch"
                );

                // Enforced options — msgType 1 & 2 (170k gas)
                assertEq(oft.enforcedOptions(peerEid, 1), expectedOptions, "enforcedOptions(1) mismatch");
                assertEq(oft.enforcedOptions(peerEid, 2), expectedOptions, "enforcedOptions(2) mismatch");

                // Per-pathway rate limits (from registry peerLimits/peerWindows)
                (,, uint256 inLimit, uint256 inWindow) = oft.inboundRateLimits(peerEid);
                assertEq(inLimit,  DEPLOYMENT_PEER_LIMITS[i],  "inbound limit mismatch");
                assertEq(inWindow, DEPLOYMENT_PEER_WINDOWS[i], "inbound window mismatch");

                (,, uint256 outLimit, uint256 outWindow) = oft.outboundRateLimits(peerEid);
                assertEq(outLimit,  DEPLOYMENT_PEER_LIMITS[i],  "outbound limit mismatch");
                assertEq(outWindow, DEPLOYMENT_PEER_WINDOWS[i], "outbound window mismatch");

                console2.log("  peer EID verified:", peerEid);
            }

            console2.log("New-policy security config: all assertions passed!\n");
        }
    }

    /// @dev The timelock cannot list its role holders. This checks the holders the deploy scripts could leave behind;
    /// tools/verify-deployment.mjs rebuilds the full list from the role events.
    function _verifyTimelock(EtherFiTimelock timelock) internal view {
        assertEq(timelock.getMinDelay(), 3 days, "timelock delay mismatch");

        bytes32[4] memory roles = [
            timelock.DEFAULT_ADMIN_ROLE(), timelock.PROPOSER_ROLE(), timelock.EXECUTOR_ROLE(), timelock.CANCELLER_ROLE()
        ];
        address[4] memory outsiders = [address(0), DEPLOYER_ADDRESS, DEPLOYMENT_OFT, PAUSER_EOA];
        for (uint256 i = 0; i < roles.length; i++) {
            // The timelock administers itself; the Safe holds only the operating roles.
            assertEq(timelock.hasRole(roles[i], address(timelock)), i == 0, "unexpected timelock self role");
            assertEq(timelock.hasRole(roles[i], DEPLOYMENT_CONTRACT_CONTROLLER), i != 0, "unexpected Safe role");
            for (uint256 j = 0; j < outsiders.length; j++) {
                assertFalse(timelock.hasRole(roles[i], outsiders[j]), "unexpected timelock role holder");
            }
        }
    }

    function _verifyPinnedLibraries(ILayerZeroEndpointV2 lzEndpoint, uint32 peerEid) internal view {
        assertFalse(lzEndpoint.isDefaultSendLibrary(DEPLOYMENT_OFT, peerEid), "send library not pinned");
        assertEq(lzEndpoint.getSendLibrary(DEPLOYMENT_OFT, peerEid), DEPLOYMENT_SEND_LIB_302, "send library mismatch");
        (address receiveLib, bool isDefault) = lzEndpoint.getReceiveLibrary(DEPLOYMENT_OFT, peerEid);
        assertFalse(isDefault, "receive library not pinned");
        assertEq(receiveLib, DEPLOYMENT_RECEIVE_LIB_302, "receive library mismatch");
    }
}

// allows us to interface with the delegates function that isn't defined in the ILayerZeroEndpointV2 interface
interface LZEndpoint {
    function delegates(address) external view returns (address);
}
