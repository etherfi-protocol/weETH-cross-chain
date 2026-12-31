// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ChainFork} from "./base/ChainFork.sol";

// OZ v5 ProxyAdmin surface (these admins expose upgradeAndCall + Ownable).
interface IProxyAdmin {
    function owner() external view returns (address);
    function upgradeAndCall(address proxy, address impl, bytes calldata data) external payable;
}

// The native-minting ProxyAdmins on Ethereum and Optimism belong to the upgrade timelock, and the controller Safe that
// held them before cannot upgrade. The bundles that moved them:
//   output/ethereum-NativeMinting-ProxyAdmin-ToTimelock.json   (L1 controller Safe)
//   output/optimism-NativeMinting-ProxyAdmin-ToTimelock.json   (OP controller Safe)
//
// Run (reads WEETH_RPC_<chain>, or the registry RPC):
//   forge test --match-path test/NativeMintingUpgradeTimelock.t.sol -vv
contract NativeMintingUpgradeTimelockTest is ChainFork {
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    // --- Ethereum ---
    address constant ETH_SAFE = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC; // L1 controller Safe
    address constant ETH_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761; // L1 upgrade timelock
    address constant L1_SYNCPOOL = 0xD789870beA40D056A4d26055d0bEFcC8755DA146;
    address constant L1_SYNCPOOL_PA = 0xDBf6bE120D4dc72f01534673a1223182D9F6261D;

    // --- Optimism ---
    address constant OP_SAFE = 0x764682c769CcB119349d92f1B63ee1c03d6AECFf; // OP controller Safe
    address constant OP_TIMELOCK = 0x851Dd540f4D2Ec78120De0a0cc87B21EdE5Df5C6; // canonical L2 timelock
    address constant OP_SYNCPOOL = 0xC9475e18E2C5C26EA6ADCD55fabE07920beA887e;
    address constant OP_SYNCPOOL_PA = 0xecA0b8088bF30eFd476F0a4e6b7e4B5D652b1ded;
    address constant OP_EXCHRATE = 0xAaE0d7D8147C9f2C39A0B19974f8E684fA2bbA6f;
    address constant OP_EXCHRATE_PA = 0x5ab0DCe5dbef9C0284fBdb34a8f8e3CF5216bA2c;
    address constant OP_RATELIMITER = 0x9685Ff6E421F163A9A2FbB831F28344f8e4a964a;
    address constant OP_RATELIMITER_PA = 0xc706AC2F5c9332890A7DC37837675ed3dd116416;

    /// @dev The ProxyAdmin really administers the proxy, the timelock owns it and the Safe is refused.
    function _assertOnlyTimelockUpgrades(address pa, address proxy, address safe, address timelock) internal {
        assertEq(address(uint160(uint256(vm.load(proxy, ADMIN_SLOT)))), pa, "not the admin of the proxy");
        assertEq(IProxyAdmin(pa).owner(), timelock, "admin owner is not the timelock");

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, safe));
        IProxyAdmin(pa).upgradeAndCall(proxy, address(0xdEaD), "");
    }

    function test_ethereum_native_minting_admin_belongs_to_the_timelock() public {
        _fork("ethereum");
        _assertOnlyTimelockUpgrades(L1_SYNCPOOL_PA, L1_SYNCPOOL, ETH_SAFE, ETH_TIMELOCK);
    }

    function test_optimism_native_minting_admins_belong_to_the_timelock() public {
        _fork("op");
        _assertOnlyTimelockUpgrades(OP_SYNCPOOL_PA, OP_SYNCPOOL, OP_SAFE, OP_TIMELOCK);
        _assertOnlyTimelockUpgrades(OP_EXCHRATE_PA, OP_EXCHRATE, OP_SAFE, OP_TIMELOCK);
        _assertOnlyTimelockUpgrades(OP_RATELIMITER_PA, OP_RATELIMITER, OP_SAFE, OP_TIMELOCK);
    }
}
