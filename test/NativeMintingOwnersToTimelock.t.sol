// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from
    "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

interface IDelegates {
    function delegates(address oapp) external view returns (address);
}

/**
 * @dev Replays the bundles listed in NATIVE-MINTING-UPGRADE-TIMELOCK.md against live state, as the accounts that sign
 * them, and checks who holds each authority afterwards.
 * Needs L1_FORK_RPC, OP_FORK_RPC, BASE_FORK_RPC and PLASMA_FORK_RPC. A test is skipped when its RPC is not set.
 */
contract NativeMintingOwnersToTimelockTest is Test {
    address constant L1_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address constant L2_TIMELOCK = 0x851Dd540f4D2Ec78120De0a0cc87B21EdE5Df5C6;
    address constant L1_CONTROLLER = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
    address constant L2_CONTROLLER = 0x7a00657a45420044bc526B90Ad667aFfaee0A868;
    address constant L1_SYNC_POOL = 0xD789870beA40D056A4d26055d0bEFcC8755DA146;
    address constant ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    address constant OFT = 0xA3D68b74bF0528fdD07263c60d6488749044914b;
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    /// @dev `receiverAdminMoves` is false where the receiver's ProxyAdmin is not part of the bundle.
    struct Lane {
        string name;
        bool receiverAdminMoves;
        address dummyToken;
        address receiver;
    }

    function _lanes() private pure returns (Lane[7] memory) {
        return [
            Lane("op", true, 0x6a26E8894B9BBD684A13647f67822ef142E0E45e, 0x23CA5E5300d3b35a47DFeF6A36Ecba5AC0a96E03),
            Lane("base", false, 0x0295E0CE709723FB25A28b8f67C54a488BA5aE46, 0x8963C96186bd05995AdaA9E1fda25B7181CCBc37),
            Lane("linea", false, 0x61Ff310aC15a517A846DA08ac9f9abf2A0f9A2bf, 0x6F149F8bf1CB0245e70171c9972059C22294aa35),
            Lane("blast", true, 0x83998e169026136760bE6AF93e776C2F352D4b28, 0x27e120C518a339c3d8b665E56c4503DF785985c2),
            Lane("mode", true, 0xDc400f3da3ea5Df0B7B6C127aE2e54CE55644CF3, 0xC8Ad0949f33F02730cFf3b96E7F067E83De1696f),
            Lane("scroll", true, 0x641B33A2e1e46F3af8f3f0F9249e9111F24A51B3, 0xb7c7CC336390c26BF6eC810e2f79BccBDb660567),
            Lane("bera", true, 0x59e01112BE736db14E6A417ee7FE3162ffE94902, 0xc943e81200825A3c65364a919c691511eC4D3fD3)
        ];
    }

    function test_ethereum_receivers_and_dummy_tokens_move_to_the_timelock() public {
        _fork("L1_FORK_RPC");

        _runBundle("ethereum-NativeMinting-Receivers-DummyTokens-ToTimelock", L1_CONTROLLER);

        Lane[7] memory lanes = _lanes();
        for (uint256 i = 0; i < lanes.length; i++) {
            Lane memory lane = lanes[i];
            assertEq(Ownable(lane.receiver).owner(), L1_TIMELOCK, string.concat(lane.name, ": receiver owner"));
            if (lane.receiverAdminMoves) {
                _assertOnlyTimelockUpgrades(lane.receiver, string.concat(lane.name, ": receiver"));
            }
            _assertOnlyTimelockUpgrades(lane.dummyToken, string.concat(lane.name, ": dummy token"));

            AccessControl token = AccessControl(lane.dummyToken);
            assertTrue(token.hasRole(0x00, L1_TIMELOCK), string.concat(lane.name, ": timelock is not admin"));
            assertFalse(token.hasRole(0x00, L1_CONTROLLER), string.concat(lane.name, ": Safe is still admin"));
            assertTrue(
                token.hasRole(keccak256("MINTER_ROLE"), L1_SYNC_POOL), string.concat(lane.name, ": minter was lost")
            );
        }
    }

    function test_optimism_pool_delegate_moves_to_the_timelock() public {
        _fork("OP_FORK_RPC");
        _assertDelegateMoves("optimism", 0xC9475e18E2C5C26EA6ADCD55fabE07920beA887e);
    }

    function test_base_pool_delegate_moves_to_the_timelock() public {
        _fork("BASE_FORK_RPC");
        _assertDelegateMoves("base", 0xc38e046dFDAdf15f7F56853674242888301208a5);
    }

    function test_plasma_oft_loses_timelock_admin() public {
        _fork("PLASMA_FORK_RPC");
        TimelockController timelock = TimelockController(payable(L2_TIMELOCK));
        assertTrue(timelock.hasRole(0x00, OFT), "already revoked");

        _scheduleAndExecute("plasma-Timelock-Revoke-OFT-Admin");

        assertFalse(timelock.hasRole(0x00, OFT), "OFT is still a timelock admin");
        assertTrue(timelock.hasRole(0x00, L2_TIMELOCK), "timelock lost its own admin role");
    }

    function _assertDelegateMoves(string memory chain, address pool) private {
        assertNotEq(IDelegates(ENDPOINT).delegates(pool), L2_TIMELOCK, "already moved");
        _scheduleAndExecute(string.concat(chain, "-NativeMinting-Pool-Delegate-ToTimelock"));
        assertEq(IDelegates(ENDPOINT).delegates(pool), L2_TIMELOCK, "pool delegate");
    }

    function _scheduleAndExecute(string memory bundle) private {
        _runBundle(string.concat(bundle, "-schedule"), L2_CONTROLLER);
        vm.warp(block.timestamp + TimelockController(payable(L2_TIMELOCK)).getMinDelay());
        _runBundle(string.concat(bundle, "-execute"), L2_CONTROLLER);
    }

    function _assertOnlyTimelockUpgrades(address proxy, string memory label) private {
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ADMIN_SLOT)))));
        assertEq(admin.owner(), L1_TIMELOCK, string.concat(label, " ProxyAdmin owner"));

        vm.prank(L1_CONTROLLER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, L1_CONTROLLER));
        admin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), address(this), "");
    }

    function _runBundle(string memory name, address signer) private {
        string memory json = vm.readFile(string.concat("./output/", name, ".json"));
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid, "bundle is for another chain");
        assertEq(vm.parseJsonAddress(json, ".safeAddress"), signer, "bundle is for another Safe");

        for (uint256 i = 0; vm.keyExistsJson(json, _tx(i, "")); i++) {
            address to = vm.parseJsonAddress(json, _tx(i, ".to"));
            bytes memory data = vm.parseJsonBytes(json, _tx(i, ".data"));
            vm.prank(signer);
            (bool ok,) = to.call(data);
            assertTrue(ok, string.concat(name, ": transaction ", vm.toString(i), " reverted"));
        }
    }

    function _tx(uint256 i, string memory field) private pure returns (string memory) {
        return string.concat(".transactions[", vm.toString(i), "]", field);
    }

    function _fork(string memory rpcEnv) private {
        string memory rpc = vm.envOr(rpcEnv, string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
    }
}
