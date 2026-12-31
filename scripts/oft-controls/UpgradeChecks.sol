// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {ControlsBase, IOwned, console} from "./ControlsBase.sol";
import {OFTControls} from "../../contracts/OFTControls.sol";
import {PairwiseRateLimiter} from "../../contracts/PairwiseRateLimiter.sol";
import {DeliveryGas} from "../../utils/DeliveryGas.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

interface IEnforcedOptions {
    function enforcedOptions(uint32 eid, uint16 msgType) external view returns (bytes memory);
}

/**
 * @notice The state one chain must be in after its OFT controls upgrade. Prints one OK or FAIL row per check and
 * counts the failures. UpgradeBatch runs it on the simulated result, CheckUpgrade on the live chain.
 */
abstract contract UpgradeChecks is ControlsBase {
    uint256 internal failures;

    function _checkUpgraded() internal returns (uint256) {
        failures = 0;
        _checkCodeAndOwners();
        if (failures == 0) {
            _checkRoles();
            _checkControls();
            _checkLaneState();
        } else {
            console.log("FAIL the rest was not checked: fix the rows above first");
        }
        return failures;
    }

    function _checkCodeAndOwners() private {
        address impl = _slotAddress(IMPLEMENTATION_SLOT);
        console.log("     implementation", impl);
        _row(impl.codehash == _expectedCodehash(), "implementation code equals the local build, BLOCKED_LIB included");
        _row(
            _staticAddress(target.endpoint, abi.encodeWithSignature("blockedLibrary()")) == target.blockedLib,
            "BLOCKED_LIB is the endpoint's blockedLibrary"
        );
        _row(_slotAddress(ADMIN_SLOT) == target.proxyAdmin, "proxy admin is the registry PROXY_ADMIN");
        // The adapter's ProxyAdmin belongs to the 10-day upgrade timelock, the constant in GnosisHelpers.
        address upgradeOwner = target.adapter ? timelock : target.timelock;
        _row(IOwned(target.proxyAdmin).owner() == upgradeOwner, "ProxyAdmin owner is the upgrade timelock");
        _row(IOwned(target.oft).owner() == target.timelock, "OFT owner is the registry TIMELOCK");
        _row(
            _staticAddress(target.endpoint, abi.encodeWithSignature("delegates(address)", target.oft)) == target.timelock,
            "LayerZero delegate is the registry TIMELOCK"
        );
    }

    function _checkRoles() private {
        Role[] memory roles = _roles();
        for (uint256 i = 0; i < roles.length; i++) {
            address[] memory want = _policyHolders(roles[i].key);
            (address[] memory live, bool complete) = _liveHolders(roles[i]);
            bool same = true;
            for (uint256 j = 0; j < want.length; j++) {
                if (_contains(live, want[j])) continue;
                same = false;
                console.log("     missing", want[j]);
            }
            for (uint256 j = 0; j < live.length; j++) {
                if (_contains(want, live[j])) continue;
                same = false;
                console.log("     not in the policy", live[j]);
            }
            _row(same, string.concat(roles[i].key, " holders equal registry/oft-controls.json"));
            if (!complete) console.log("     NOTE: the RPC gave no full RoleGranted history, so an extra holder would not show");
        }
    }

    function _checkControls() private {
        OFTControls oft = OFTControls(target.oft);
        uint8 mode = _policyMode();
        _row(uint8(oft.allowlistMode()) == mode, "allowlist mode equals the policy");
        address escrow = oft.creditRedirectConfig().escrow;
        address allowlist = oft.creditRedirectConfig().allowlist;
        _row(escrow == _policyEscrow(), "credit redirect escrow equals the policy");
        _row(allowlist == target.oft, "credit redirect uses the OFT's own allowlist");
        _row(!PausableUpgradeable(target.oft).paused(), "bridge is not paused");
        if (target.adapter) {
            (,, uint256 limit, uint256 window) =
                PairwiseRateLimiter(target.oft).inboundRateLimits(AGGREGATE_INBOUND_EID);
            (uint256 wantLimit, uint256 wantWindow) = _policyAggregate();
            _row(limit == wantLimit && window == wantWindow, "aggregate inbound cap equals the policy");
        }
    }

    function _checkLaneState() private {
        string memory unexpected = _unexpectedPeers();
        if (bytes(unexpected).length != 0) console.log("     endpoint ids", unexpected);
        _row(bytes(unexpected).length == 0, "every live peer is a registry OFT");
        string[] memory lanes = _liveLanes();
        for (uint256 i = 0; i < lanes.length; i++) {
            uint32 eid = _eidOf(lanes[i]);
            if (OFTControls(target.oft).isLanePaused(eid)) _row(false, string.concat("lane is not paused: ", lanes[i]));
            uint128 want = DeliveryGas.forDestination(eid);
            if (_enforcedGas(eid, 1) < want || _enforcedGas(eid, 2) < want) {
                _row(false, string.concat("enforced gas is at least the policy value: ", lanes[i]));
            }
        }
        console.log("     live lanes checked for a pause and for enforced gas:", lanes.length);
    }

    function _enforcedGas(uint32 eid, uint16 msgType) internal view returns (uint128) {
        return DeliveryGas.decode(IEnforcedOptions(target.oft).enforcedOptions(eid, msgType));
    }

    /// @dev The cap has to be set: an unset cap is a limit of 0 and would stop every inbound transfer.
    function _policyAggregate() internal view returns (uint256 limit, uint256 window) {
        string memory limitKey = ".chains.ethereum.aggregateInboundLimit";
        string memory windowKey = ".chains.ethereum.aggregateInboundWindow";
        require(vm.keyExistsJson(policy, limitKey), "registry/oft-controls.json: aggregateInboundLimit is missing");
        require(vm.keyExistsJson(policy, windowKey), "registry/oft-controls.json: aggregateInboundWindow is missing");
        string memory text = vm.parseJsonString(policy, limitKey);
        require(bytes(text).length != 0, "registry/oft-controls.json: aggregateInboundLimit is empty");
        limit = vm.parseUint(text);
        window = vm.parseJsonUint(policy, windowKey);
        require(limit != 0, "registry/oft-controls.json: aggregateInboundLimit is 0");
        _requireSaneWindow(window, "aggregate inbound");
    }

    function _requireSaneWindow(uint256 window, string memory what) internal pure {
        require(window != 0 && window <= 30 days, string.concat(what, " window must be 1 second to 30 days"));
    }

    function _row(bool ok, string memory what) private {
        if (!ok) failures++;
        console.log(ok ? "OK  " : "FAIL", what);
    }
}
