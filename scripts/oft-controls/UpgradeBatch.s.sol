// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {IOwned, console} from "./ControlsBase.sol";
import {IEnforcedOptions, UpgradeChecks} from "./UpgradeChecks.sol";
import {DeliveryGas} from "../../utils/DeliveryGas.sol";

interface ITimelock {
    function getMinDelay() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external;
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external payable;
}

/**
 * @notice Builds the timelock batches that upgrade one weETH OFT (or the Ethereum adapter) to the OFT controls
 * implementation, hand out the roles, turn on the allowlist mode and raise the enforced delivery gas. Authorities
 * and current values come from live state, the wanted values from registry/oft-controls.json and registry/policy.json:
 * - the implementation must have the code hash of a local build,
 * - the timelocks are the live owners of the ProxyAdmin and of the OFT,
 * - the proposer is the first address in registry/oft-controls.json that holds PROPOSER_ROLE on that timelock,
 * - a role is granted only when the holder does not hold it now, and enforced gas is only ever raised,
 * - every live peer must be a registry OFT, and no lane may send more than the other side accepts,
 * - on Ethereum the aggregate inbound cap is set inside upgradeAndCall because an unset cap (limit 0) would stop
 *   every inbound transfer, and the ProxyAdmin owner (10-day timelock) is not the adapter owner (48 h timelock).
 *
 * Needs the implementation from DeployImpl.s.sol:
 *   TARGET_CHAIN=base OFT_CONTROLS_IMPL=0x... forge script scripts/oft-controls/UpgradeBatch.s.sol --rpc-url <rpc> \
 *     --disable-block-gas-limit
 *
 * The lane check reads every other chain from WEETH_RPC_<chain>, or from the registry RPC. A chain without a working
 * RPC stops the build unless OFT_CONTROLS_UNCHECKED_LANES names it (comma separated).
 *
 * Runs every batch through the timelocks on the fork, checks the result, and only then writes Safe bundles to
 * <OFT_CONTROLS_OUT>/<target>-<batch>-{schedule,execute}.json (default output/oft-controls). Bundles from an
 * earlier run of the same chain are deleted first, so a failed build leaves none behind.
 *
 * An L2 has one timelock and one batch, `upgrade`. Ethereum has three: `options` raises the enforced gas and can run
 * at any time, `upgrade` goes through the ProxyAdmin timelock, and `roles` is scheduled after the upgrade executes.
 *
 * test/OFTControlsUpgradeFork.t.sol runs this script on forks and pushes the bundles through the real timelocks.
 */
contract UpgradeBatch is UpgradeChecks {
    struct Call {
        address target;
        bytes data;
        string note;
    }

    struct Batch {
        string name;
        address timelock;
        address proposer;
        address executor;
        uint256 delay;
        bytes schedule;
        bytes execute;
    }

    struct EnforcedOptionParam {
        uint32 eid;
        uint16 msgType;
        bytes options;
    }

    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");

    address internal impl;
    Call[] internal upgradeCalls;
    Call[] internal roleCalls;
    Call[] internal optionCalls;
    EnforcedOptionParam[] internal raisedOptions;

    function run() external {
        build(vm.envString("TARGET_CHAIN"), vm.envAddress("OFT_CONTROLS_IMPL"));
    }

    function build(string memory chain, address implementation) public {
        _load(chain);
        _removeBundles();
        require(_inRollout(), string.concat("registry/oft-controls.json does not list ", chain));
        impl = implementation;
        _checkLiveContracts();
        _checkPolicy();
        _checkLanes();
        _buildCalls();
        Batch[] memory batches = _batches();
        _simulate(batches);
        _write(batches);
    }

    // ---------------------------------------------------------------------------------------------
    // checks before building
    // ---------------------------------------------------------------------------------------------

    function _checkLiveContracts() internal {
        require(impl.code.length != 0, "no code at OFT_CONTROLS_IMPL: run DeployImpl first");
        require(impl.codehash == _expectedCodehash(), "OFT_CONTROLS_IMPL code differs from the local build");
        require(_slotAddress(ADMIN_SLOT) == target.proxyAdmin, "registry PROXY_ADMIN is not the proxy's admin");
        require(_slotAddress(IMPLEMENTATION_SLOT) != impl, "already on this implementation");
        require(IOwned(target.proxyAdmin).owner().code.length != 0, "ProxyAdmin owner is not a timelock contract");
        require(IOwned(target.oft).owner() == target.timelock, "OFT owner is not the registry TIMELOCK");
        require(
            _staticAddress(target.oft, abi.encodeWithSignature("endpoint()")) == target.endpoint,
            "registry L2_ENDPOINT differs from the live OFT"
        );
        // blockPathway switches lanes to this library, so it must be the one the endpoint created and registered
        require(
            _staticAddress(target.endpoint, abi.encodeWithSignature("blockedLibrary()")) == target.blockedLib,
            "registry BLOCKED_LIB is not the endpoint's blockedLibrary"
        );
    }

    function _checkPolicy() internal view {
        _requireHolders("pauser");
        _requireHolders("unpauser");
        address[] memory operators = _policyHolders("messageOperator");
        for (uint256 i = 0; i < operators.length; i++) {
            require(operators[i].code.length != 0, "messageOperator must be a contract (a Safe)");
        }
        uint8 mode = _policyMode();
        // the WHITELISTER fills the list after the upgrade, so this batch would switch it on empty
        require(mode != 2, "Whitelist mode with an empty whitelist would block every transfer");
        address escrow = _policyEscrow();
        require(escrow.code.length != 0, "escrow has no code on this chain");
        require(escrow != target.oft && !(target.adapter && escrow == L1_WEETH), "escrow is the OFT or the locked token");
    }

    function _requireHolders(string memory role) private view {
        address[] memory holders = _policyHolders(role);
        require(holders.length != 0, string.concat("registry/oft-controls.json leaves no ", role));
        for (uint256 i = 0; i < holders.length; i++) {
            require(holders[i] != address(0), string.concat("registry/oft-controls.json has a zero ", role));
        }
    }

    /// @dev Both directions of every live lane: what the source may send must fit what the destination accepts.
    function _checkLanes() internal view {
        string memory unexpected = _unexpectedPeers();
        require(
            bytes(unexpected).length == 0,
            string.concat("live peers that registry/chains.json does not list, endpoint ids: ", unexpected)
        );
        string[] memory lanes = _liveLanes();
        require(lanes.length != 0, "the OFT has no live lane");
        string[] memory unchecked_ = _uncheckedLanes();
        uint256 largest;
        uint256 sumLimits;
        for (uint256 i = 0; i < lanes.length; i++) {
            uint32 eid = _eidOf(lanes[i]);
            uint256 outbound = _limit(target.oft, "outbound", eid, lanes[i]);
            uint256 inbound = _limit(target.oft, "inbound", eid, lanes[i]);
            if (inbound > largest) largest = inbound;
            sumLimits += inbound;
            bool skip;
            for (uint256 j = 0; j < unchecked_.length; j++) {
                if (keccak256(bytes(unchecked_[j])) == keccak256(bytes(lanes[i]))) skip = true;
            }
            if (skip) console.log("NOT CHECKED: limits and enforced gas on the other side of lane", lanes[i]);
            else _checkOtherSide(lanes[i], outbound, inbound);
        }
        console.log("live lanes", lanes.length);
        if (target.adapter) _checkAggregate(largest, sumLimits);
    }

    function _uncheckedLanes() internal view virtual returns (string[] memory) {
        return vm.envOr("OFT_CONTROLS_UNCHECKED_LANES", ",", new string[](0));
    }

    /// @dev One live lane limit of the target, with a window check when the lane is open.
    function _limit(address oft, string memory direction, uint32 eid, string memory lane)
        private
        view
        returns (uint256 limit)
    {
        (bool ok, bytes memory ret) =
            oft.staticcall(abi.encodeWithSignature(string.concat(direction, "RateLimits(uint32)"), eid));
        require(ok, "could not read the live rate limits");
        uint256 window;
        (,, limit, window) = abi.decode(ret, (uint256, uint256, uint256, uint256));
        if (limit != 0) _requireSaneWindow(window, string.concat(direction, " lane ", lane));
    }

    function _checkOtherSide(string memory lane, uint256 outbound, uint256 inbound) private view {
        address other = vm.parseJsonAddress(registry, string.concat(".", lane, ".OFT"));
        (,, uint256 theirInbound,) = abi.decode(
            _callOther(lane, other, abi.encodeWithSignature("inboundRateLimits(uint32)", target.eid)),
            (uint256, uint256, uint256, uint256)
        );
        (,, uint256 theirOutbound,) = abi.decode(
            _callOther(lane, other, abi.encodeWithSignature("outboundRateLimits(uint32)", target.eid)),
            (uint256, uint256, uint256, uint256)
        );
        require(outbound <= theirInbound, string.concat(target.name, " may send more than this chain accepts: ", lane));
        require(theirOutbound <= inbound, string.concat("this chain may send more than we accept: ", lane));

        uint128 want = DeliveryGas.forDestination(target.eid);
        for (uint16 msgType = 1; msgType <= 2; msgType++) {
            bytes memory ret =
                _callOther(lane, other, abi.encodeCall(IEnforcedOptions.enforcedOptions, (target.eid, msgType)));
            uint128 live = DeliveryGas.decode(abi.decode(ret, (bytes)));
            if (live >= want) continue;
            console.log("NOTE: %s enforces %s gas toward this chain, the policy wants %s", lane, live, want);
            console.log("  raise it before this upgrade executes, msgType", msgType);
        }
    }

    /// @dev A cap below the largest lane would make that lane's own limit unreachable. The script also prints the
    /// sum of the lane limits: with a cap below the sum, busy lanes can use up each other's room.
    function _checkAggregate(uint256 largestLane, uint256 sumLimits) private view {
        (uint256 cap, uint256 window) = _policyAggregate();
        console.log("aggregate inbound cap from policy (wei)", cap);
        console.log("  window (s)", window);
        console.log("  largest live inbound lane limit (wei)", largestLane);
        console.log("  sum of live inbound lane limits (wei)", sumLimits);
        require(cap >= largestLane, "aggregate inbound cap is below the largest inbound lane limit");
        if (cap < sumLimits) console.log("  NOTE: the cap is below the sum, so it can bind before the lane limits do");
    }

    // ---------------------------------------------------------------------------------------------
    // calls
    // ---------------------------------------------------------------------------------------------

    function _buildCalls() internal {
        bytes memory initCall;
        if (target.adapter) {
            (uint256 cap, uint256 window) = _policyAggregate();
            initCall = abi.encodeWithSignature("initializeAggregateInboundLimit(uint256,uint256)", cap, window);
        }
        upgradeCalls.push(
            Call(
                target.proxyAdmin,
                abi.encodeWithSignature("upgradeAndCall(address,address,bytes)", target.oft, impl, initCall),
                target.adapter
                    ? "ProxyAdmin.upgradeAndCall to the controls implementation, setting the aggregate inbound cap"
                    : "ProxyAdmin.upgradeAndCall to the controls implementation"
            )
        );
        Role[] memory roles = _roles();
        _checkMinters(roles[0]);
        for (uint256 i = 0; i < roles.length; i++) _grantAll(roles[i]);

        // the escrow first: the contract refuses an enforced mode without one
        roleCalls.push(
            Call(
                target.oft,
                abi.encodeWithSignature("setCreditRedirectConfig((address,address))", target.oft, _policyEscrow()),
                string.concat("set the credit redirect escrow to ", vm.toString(_policyEscrow()))
            )
        );
        uint8 mode = _policyMode();
        if (mode != 0) {
            roleCalls.push(
                Call(target.oft, abi.encodeWithSignature("setAllowlistMode(uint8)", mode), "turn on Blacklist mode")
            );
        }
        _raiseEnforcedGas();
    }

    /// @dev An L2 token on OpenZeppelin roles loses them in the upgrade, so a minter only stays when the policy
    /// lists it. The build stops on a live minter the policy misses, and on a policy minter that is not live.
    function _checkMinters(Role memory minter) private {
        if (target.adapter) return;
        address[] memory listed = _policyHolders(minter.key);
        (address[] memory live, bool complete) = _liveHolders(minter);
        for (uint256 i = 0; i < live.length; i++) {
            require(
                _contains(listed, live[i]),
                string.concat("live minter missing from registry/oft-controls.json: ", vm.toString(live[i]))
            );
        }
        for (uint256 i = 0; i < listed.length; i++) {
            require(
                _contains(live, listed[i]),
                string.concat("policy minter does not hold the role today: ", vm.toString(listed[i]))
            );
        }
        if (complete) return;
        console.log("NOTE: this RPC does not serve the full RoleGranted history, so a live minter outside");
        console.log("  registry/oft-controls.json would not show. Check the MINTER_ROLE events in an explorer.");
    }

    function _grantAll(Role memory role) private {
        address[] memory holders = _policyHolders(role.key);
        if (holders.length == 0) console.log("SKIP %s: no holder in registry/oft-controls.json", role.key);
        for (uint256 i = 0; i < holders.length; i++) {
            // L2 roles from before the controls do not carry over the upgrade, so there every grant is new
            bool kept = target.adapter || !_usesAccessControl();
            if (kept && _holds(holders[i], role)) {
                console.log("KEEP %s %s: already holds it", role.key, holders[i]);
                continue;
            }
            bytes memory data = target.adapter
                ? abi.encodeWithSignature("grantRole(bytes32,address)", role.ozRole, holders[i])
                : abi.encodeWithSignature("setRole(address,uint256,bool)", holders[i], role.id, true);
            string memory note = string.concat("grant ", role.key, " to ", vm.toString(holders[i]));
            roleCalls.push(Call(target.oft, data, note));
            console.log("GRANT %s %s", role.key, holders[i]);
        }
    }

    /// @dev Raises the enforced gas of a live lane to the policy value of its destination. Never lowers it.
    function _raiseEnforcedGas() private {
        string[] memory lanes = _liveLanes();
        for (uint256 i = 0; i < lanes.length; i++) {
            uint32 eid = _eidOf(lanes[i]);
            uint128 want = DeliveryGas.forDestination(eid);
            for (uint16 msgType = 1; msgType <= 2; msgType++) {
                uint128 live = _enforcedGas(eid, msgType);
                if (live >= want) continue;
                raisedOptions.push(EnforcedOptionParam(eid, msgType, DeliveryGas.encode(want)));
                console.log("RAISE enforced gas to %s, msgType %s: now %s", lanes[i], msgType, live);
            }
        }
        if (raisedOptions.length == 0) return;
        EnforcedOptionParam[] memory params = raisedOptions;
        bytes memory data = abi.encodeWithSignature("setEnforcedOptions((uint32,uint16,bytes)[])", params);
        optionCalls.push(Call(target.oft, data, "raise the enforced delivery gas"));
    }

    // ---------------------------------------------------------------------------------------------
    // timelock batches
    // ---------------------------------------------------------------------------------------------

    function _batches() internal view returns (Batch[] memory batches) {
        address upgradeTimelock = IOwned(target.proxyAdmin).owner();
        address roleTimelock = IOwned(target.oft).owner();
        if (upgradeTimelock == roleTimelock) {
            batches = new Batch[](1);
            batches[0] = _batch("upgrade", upgradeTimelock, _join(_join(upgradeCalls, roleCalls), optionCalls));
            return batches;
        }
        uint256 n;
        batches = new Batch[](optionCalls.length == 0 ? 2 : 3);
        if (optionCalls.length != 0) batches[n++] = _batch("options", roleTimelock, optionCalls);
        batches[n++] = _batch("upgrade", upgradeTimelock, upgradeCalls);
        batches[n] = _batch("roles", roleTimelock, roleCalls);
    }

    function _join(Call[] memory a, Call[] memory b) private pure returns (Call[] memory out) {
        out = new Call[](a.length + b.length);
        for (uint256 i = 0; i < out.length; i++) out[i] = i < a.length ? a[i] : b[i - a.length];
    }

    function _batch(string memory name, address timelock_, Call[] memory calls) private view returns (Batch memory b) {
        address[] memory targets = new address[](calls.length);
        uint256[] memory values = new uint256[](calls.length);
        bytes[] memory payloads = new bytes[](calls.length);
        console.log("---- batch %s on timelock %s (%s calls)", name, timelock_, calls.length);
        for (uint256 i = 0; i < calls.length; i++) {
            targets[i] = calls[i].target;
            payloads[i] = calls[i].data;
            console.log("  %s: %s", i + 1, calls[i].note);
        }

        b.name = name;
        b.timelock = timelock_;
        b.delay = ITimelock(timelock_).getMinDelay();
        b.proposer = _pick(timelock_, PROPOSER_ROLE);
        b.executor =
            ITimelock(timelock_).hasRole(EXECUTOR_ROLE, address(0)) ? b.proposer : _pick(timelock_, EXECUTOR_ROLE);
        console.log("  delay %s s, proposer %s, executor %s", b.delay, b.proposer, b.executor);

        bytes32 salt_ = keccak256(abi.encodePacked("oft-controls-v1-", target.name, "-", name));
        b.schedule =
            abi.encodeCall(ITimelock.scheduleBatch, (targets, values, payloads, bytes32(0), salt_, b.delay));
        b.execute = abi.encodeCall(ITimelock.executeBatch, (targets, values, payloads, bytes32(0), salt_));
    }

    function _pick(address timelock_, bytes32 role) private view returns (address) {
        address[] memory candidates = vm.parseJsonAddressArray(policy, ".proposers");
        for (uint256 i = 0; i < candidates.length; i++) {
            if (ITimelock(timelock_).hasRole(role, candidates[i])) return candidates[i];
        }
        revert(
            string.concat(
                "no address in registry/oft-controls.json proposers holds the role on timelock ", vm.toString(timelock_)
            )
        );
    }

    /// @dev Schedules, waits and executes every batch as the real Safes, then runs the post-upgrade checks.
    function _simulate(Batch[] memory batches) internal {
        uint256 id = vm.snapshotState();
        for (uint256 i = 0; i < batches.length; i++) {
            _prankFunded(batches[i].proposer);
            _call(batches[i].timelock, batches[i].schedule, string.concat("schedule ", batches[i].name));
            vm.warp(vm.getBlockTimestamp() + batches[i].delay);
            _prankFunded(batches[i].executor);
            _call(batches[i].timelock, batches[i].execute, string.concat("execute ", batches[i].name));
        }
        console.log("---- state after the simulated batches");
        require(_checkUpgraded() == 0, "the simulated upgrade does not match the registry, see FAIL rows");
        require(vm.revertToState(id), "could not undo the simulation");
    }

    function _call(address to, bytes memory data, string memory what) private {
        (bool ok, bytes memory ret) = to.call(data);
        require(ok, string.concat("simulation: ", what, " reverted: ", vm.toString(ret)));
    }

    function _bundle(string memory batch, string memory step) private view returns (string memory) {
        return string.concat(_outDir(), "/", target.name, "-", batch, "-", step, ".json");
    }

    function _removeBundles() internal {
        string[3] memory names = ["options", "upgrade", "roles"];
        for (uint256 i = 0; i < names.length; i++) {
            _removeFile(_bundle(names[i], "schedule"));
            _removeFile(_bundle(names[i], "execute"));
        }
    }

    function _write(Batch[] memory batches) internal {
        vm.createDir(_outDir(), true);
        for (uint256 i = 0; i < batches.length; i++) {
            Batch memory b = batches[i];
            _writeSafeFile(_bundle(b.name, "schedule"), b.proposer, b.timelock, b.schedule);
            _writeSafeFile(_bundle(b.name, "execute"), b.executor, b.timelock, b.execute);
        }
    }
}
