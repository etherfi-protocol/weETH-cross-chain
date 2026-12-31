// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IOFT, SendParam, OFTReceipt, MessagingFee} from "@layerzerolabs/lz-evm-oapp-v2/contracts/oft/interfaces/IOFT.sol";
import {OptionsBuilder} from "@layerzerolabs/lz-evm-oapp-v2/contracts/oapp/libs/OptionsBuilder.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import "../utils/L2Constants.sol";
import "../utils/GnosisHelpers.sol";
import "../utils/LayerZeroHelpers.sol";
import {ChainFork} from "./base/ChainFork.sol";

interface IPausable {
    function paused() external view returns (bool);
}

/**
 * @dev Replays the executed output/<chain>-SecurityUpgrade.json bundles, which unpaused the bridge and set four
 * required DVNs, on the block before each one ran in April 2026. Checks the DVN config the bundle leaves and that weETH
 * can be sent. Needs WEETH_RPC_<chain> with archive state.
 */
contract SecurityUpgradeSendSimTest is ChainFork, L2Constants, GnosisHelpers {
    using OptionsBuilder for bytes;

    uint256 constant SEND_AMOUNT = 1 ether;
    address constant SENDER = address(0xBEEF);

    function testEthereumSendAfterUpgrade() public {
        _forkAt("ethereum", 24924947);
        assertTrue(IPausable(L1_OFT_ADAPTER).paused(), "already unpaused");
        executeGnosisTransactionBundle("./output/ethereum-SecurityUpgrade.json", L1_CONTRACT_CONTROLLER);

        deal(L1_WEETH, SENDER, 5 ether);
        vm.prank(SENDER);
        IERC20(L1_WEETH).approve(L1_OFT_ADAPTER, type(uint256).max);
        _assertSends(L1_OFT_ADAPTER, L1_SEND_302, L1_ENDPOINT, BASE.L2_EID);
        _assertSends(L1_OFT_ADAPTER, L1_SEND_302, L1_ENDPOINT, OP.L2_EID);
    }

    function testBaseAfterUpgrade() public { _testSafeUpgrade(BASE, 44972492); }
    function testOPAfterUpgrade() public { _testSafeUpgrade(OP, 150567892); }
    function testUnichainAfterUpgrade() public { _testSafeUpgrade(UNICHAIN, 45986240); }
    function testLineaAfterUpgrade() public { _testSafeUpgrade(LINEA, 30311865); }
    function testBeraAfterUpgrade() public { _testSafeUpgrade(BERA, 19859968); }
    function testAvaxAfterUpgrade() public { _testSafeUpgrade(AVAX, 83472512); }
    function testBnbAfterUpgrade() public { _testSafeUpgrade(BNB, 93740397); }
    function testSonicAfterUpgrade() public { _testSafeUpgrade(SONIC, 68202094); }
    function testHyperevmAfterUpgrade() public { _testSafeUpgrade(HYPEREVM, 33021656); }
    function testScrollAfterUpgrade() public { _testSafeUpgrade(SCROLL, 33424009); }
    function testModeAfterUpgrade() public { _testSafeUpgrade(MODE, 38309110); }

    function testPlasmaTimelockAfterUpgrade() public { _testTimelockUpgrade(PLASMA, 19846218); }
    function testInkTimelockAfterUpgrade() public { _testTimelockUpgrade(INK, 43392862); }

    /// @dev The Stable bridge was never paused, so its bundle holds only the DVN config.
    function testStableTimelockAfterUpgrade() public {
        _forkAt("stable", 21343959);
        _runTimelockBundles(STABLE);
        _assertL2Sends(STABLE);
    }

    function _testSafeUpgrade(ConfigPerL2 storage chain, uint256 blockBefore) internal {
        _forkAt(chain.NAME, blockBefore);
        assertTrue(IPausable(chain.L2_OFT).paused(), "already unpaused");
        _runBundle(chain, "-SecurityUpgrade.json");
        _assertL2Sends(chain);
    }

    function _testTimelockUpgrade(ConfigPerL2 storage chain, uint256 blockBefore) internal {
        _forkAt(chain.NAME, blockBefore);
        assertTrue(IPausable(chain.L2_OFT).paused(), "already unpaused");
        _runTimelockBundles(chain);
        _assertL2Sends(chain);
    }

    function _runTimelockBundles(ConfigPerL2 storage chain) internal {
        _runBundle(chain, "-SecurityUpgrade.json");
        _runBundle(chain, "-TimelockSchedule.json");
        vm.warp(block.timestamp + 3 days);
        _runBundle(chain, "-TimelockExecute.json");
    }

    function _runBundle(ConfigPerL2 storage chain, string memory suffix) internal {
        executeGnosisTransactionBundle(
            string.concat("./output/", chain.NAME, suffix), chain.L2_CONTRACT_CONTROLLER_SAFE
        );
    }

    function _assertL2Sends(ConfigPerL2 storage chain) internal {
        deal(chain.L2_OFT, SENDER, 5 ether);
        _assertSends(chain.L2_OFT, chain.SEND_302, chain.L2_ENDPOINT, L1_EID);
    }

    function _assertSends(address oft, address sendLib, address endpoint, uint32 dstEid) internal {
        assertFalse(IPausable(oft).paused(), "bridge is paused");
        UlnConfig memory uln =
            abi.decode(ILayerZeroEndpointV2(endpoint).getConfig(oft, sendLib, dstEid, 2), (UlnConfig));
        assertEq(uln.confirmations, 45, "confirmations");
        assertEq(uln.requiredDVNCount, 4, "required DVN count");

        SendParam memory param = SendParam({
            dstEid: dstEid,
            to: LayerZeroHelpers._toBytes32(SENDER),
            amountLD: SEND_AMOUNT,
            minAmountLD: SEND_AMOUNT,
            extraOptions: OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0),
            composeMsg: "",
            oftCmd: ""
        });
        MessagingFee memory fee = IOFT(oft).quoteSend(param, false);
        IERC20 token = IERC20(IOFT(oft).token());
        uint256 balance = token.balanceOf(SENDER);

        vm.deal(SENDER, fee.nativeFee);
        vm.prank(SENDER);
        (, OFTReceipt memory receipt) = IOFT(oft).send{value: fee.nativeFee}(param, fee, SENDER);
        assertEq(receipt.amountReceivedLD, SEND_AMOUNT, "amount received");
        assertEq(token.balanceOf(SENDER), balance - SEND_AMOUNT, "sender was not debited");
    }
}
