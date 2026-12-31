// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Script, console} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {EtherfiOFTUpgradeable} from "../../contracts/EtherfiOFTUpgradeable.sol";
import {EtherfiOFTAdapterUpgradeable} from "../../contracts/EtherFiOFTAdapterUpgradeable.sol";
import {GnosisHelpers} from "../../utils/GnosisHelpers.sol";

interface IOwned {
    function owner() external view returns (address);
}

/**
 * @notice What the scripts in this folder share: the registry entry of one chain, the policy in
 * registry/oft-controls.json, a local build of the implementation, and reads of roles, lanes and other chains.
 */
abstract contract ControlsBase is Script, GnosisHelpers {
    struct Target {
        string name;
        string chainId;
        uint32 eid;
        address oft;
        address endpoint;
        address blockedLib;
        address proxyAdmin;
        address timelock;
        bool adapter;
    }

    /// @dev One role under both role systems: the Solady id on the L2 token, the OpenZeppelin id on the adapter
    /// and on an L2 token that does not run the controls yet.
    struct Role {
        string key;
        uint256 id;
        bytes32 ozRole;
    }

    address internal constant L1_WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    /// @dev Adapter inbound rate limit id that caps all lanes together
    uint32 internal constant AGGREGATE_INBOUND_EID = 0;
    /// @dev Range probed for peers the registry does not know. LayerZero numbers its V2 mainnets from 30101.
    uint32 internal constant FIRST_EID = 30101;
    uint32 internal constant LAST_EID = 30450;

    Target internal target;
    string internal policy;
    string internal registry;
    /// @dev Init code hash to the code hash of its local build
    mapping(bytes32 => bytes32) private localCodehash;

    // ---------------------------------------------------------------------------------------------
    // inputs
    // ---------------------------------------------------------------------------------------------

    function _load(string memory name) internal {
        registry = vm.readFile("registry/chains.json");
        policy = _readPolicy();
        string memory p = string.concat(".", name);
        require(vm.keyExistsJson(registry, p), string.concat("registry/chains.json has no chain ", name));
        target.name = name;
        target.chainId = vm.parseJsonString(registry, string.concat(p, ".CHAIN_ID"));
        target.eid = _eidOf(name);
        target.oft = vm.parseJsonAddress(registry, string.concat(p, ".OFT"));
        target.endpoint = vm.parseJsonAddress(registry, string.concat(p, ".L2_ENDPOINT"));
        target.proxyAdmin = vm.parseJsonAddress(registry, string.concat(p, ".PROXY_ADMIN"));
        target.timelock = vm.parseJsonAddress(registry, string.concat(p, ".TIMELOCK"));
        string memory blockedKey = string.concat(p, ".BLOCKED_LIB");
        target.blockedLib =
            vm.keyExistsJson(registry, blockedKey) ? vm.parseJsonAddress(registry, blockedKey) : address(0);
        target.adapter = _isEthereum(name);
    }

    function _readPolicy() internal view virtual returns (string memory) {
        return vm.readFile("registry/oft-controls.json");
    }

    function _isEthereum(string memory name) internal pure returns (bool) {
        return keccak256(bytes(name)) == keccak256("ethereum");
    }

    function _eidOf(string memory name) internal view returns (uint32) {
        uint256 eid = vm.parseJsonUint(registry, string.concat(".", name, ".L2_EID"));
        require(eid != 0 && eid <= type(uint32).max, string.concat("registry/chains.json: bad L2_EID for ", name));
        return uint32(eid);
    }

    /// @dev Whether registry/oft-controls.json lists the chain, so it runs the controls or is about to.
    function _inRollout() internal view returns (bool) {
        return vm.keyExistsJson(policy, string.concat(".chains.", target.name));
    }

    /// @dev The chain's own policy entry wins, then the default.
    function _policyKey(string memory field) internal view returns (string memory) {
        string memory own = string.concat(".chains.", target.name, ".", field);
        return vm.keyExistsJson(policy, own) ? own : string.concat(".defaults.", field);
    }

    function _policyHolders(string memory role) internal view returns (address[] memory) {
        return vm.parseJsonAddressArray(policy, _policyKey(role));
    }

    /// @dev Policy value as the contract's enum: 0 Open, 1 Blacklist, 2 Whitelist.
    function _policyMode() internal view returns (uint8) {
        bytes32 mode = keccak256(bytes(vm.parseJsonString(policy, _policyKey("allowlistMode"))));
        if (mode == keccak256("Open")) return 0;
        if (mode == keccak256("Blacklist")) return 1;
        if (mode == keccak256("Whitelist")) return 2;
        revert("registry/oft-controls.json: allowlistMode must be Open, Blacklist or Whitelist");
    }

    function _policyEscrow() internal view returns (address) {
        return vm.parseJsonAddress(policy, _policyKey("escrow"));
    }

    function _roles() internal pure returns (Role[] memory r) {
        r = new Role[](6);
        r[0] = Role("minters", 1, keccak256("MINTER_ROLE"));
        r[1] = Role("pauser", 2, keccak256("PAUSER_ROLE"));
        r[2] = Role("unpauser", 3, keccak256("UNPAUSER_ROLE"));
        r[3] = Role("blacklister", 4, keccak256("BLACKLISTER_ROLE"));
        r[4] = Role("whitelister", 5, keccak256("WHITELISTER_ROLE"));
        r[5] = Role("messageOperator", 6, keccak256("MESSAGE_OPERATOR_ROLE"));
    }

    // ---------------------------------------------------------------------------------------------
    // implementation
    // ---------------------------------------------------------------------------------------------

    function _implInitCode() internal view returns (bytes memory) {
        require(target.blockedLib != address(0), "registry/chains.json: chain has no BLOCKED_LIB");
        return target.adapter
            ? abi.encodePacked(
                type(EtherfiOFTAdapterUpgradeable).creationCode, abi.encode(L1_WEETH, target.endpoint, target.blockedLib)
            )
            : abi.encodePacked(
                type(EtherfiOFTUpgradeable).creationCode, abi.encode(target.endpoint, target.blockedLib)
            );
    }

    /// @dev Code hash of the implementation built from this checkout for this chain. The build is deployed in the
    /// script's own EVM, never broadcast, so constructor values are part of the comparison. It uses CREATE2 because
    /// a plain CREATE from a script reverts on Base and OP, for the reason in GnosisHelpers._prankFunded.
    function _expectedCodehash() internal returns (bytes32 expected) {
        bytes memory initCode = _implInitCode();
        bytes32 key = keccak256(initCode);
        if (localCodehash[key] != bytes32(0)) return localCodehash[key];
        address local;
        assembly {
            local := create2(0, add(initCode, 32), mload(initCode), 0)
        }
        require(local != address(0), "local build of the implementation failed: add --disable-block-gas-limit");
        expected = local.codehash;
        localCodehash[key] = expected;
    }

    function _slotAddress(bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(target.oft, slot))));
    }

    // ---------------------------------------------------------------------------------------------
    // roles
    // ---------------------------------------------------------------------------------------------

    /// @dev Whether the target uses OpenZeppelin AccessControl: the adapter always does, an L2 token only before
    /// it runs the controls. The Solady roles of the L2 token have roleHolders().
    function _usesAccessControl() internal view returns (bool) {
        (bool ok, ) = _read(target.oft, abi.encodeWithSignature("roleHolders(uint256)", uint256(1)));
        return !ok;
    }

    function _holds(address holder, Role memory role) internal view returns (bool) {
        return _usesAccessControl()
            ? _staticBool(target.oft, abi.encodeWithSignature("hasRole(bytes32,address)", role.ozRole, holder))
            : _staticBool(target.oft, abi.encodeWithSignature("hasRole(address,uint256)", holder, role.id));
    }

    /// @dev Everyone who holds the role now. AccessControl has no list, so its holders come from the RoleGranted
    /// events plus the policy. `complete` is false when the RPC does not serve the full event history.
    function _liveHolders(Role memory role) internal returns (address[] memory holders, bool complete) {
        if (!_usesAccessControl()) {
            (, bytes memory ret) = _read(target.oft, abi.encodeWithSignature("roleHolders(uint256)", role.id));
            return (abi.decode(ret, (address[])), true);
        }
        address[] memory listed;
        if (vm.keyExistsJson(policy, _policyKey(role.key))) listed = _policyHolders(role.key);
        address[] memory granted;
        (granted, complete) = _grantees(role.ozRole);
        address[] memory found = new address[](listed.length + granted.length);
        uint256 n;
        for (uint256 i = 0; i < found.length; i++) {
            address who = i < listed.length ? listed[i] : granted[i - listed.length];
            if (_contains(found, who) || !_holds(who, role)) continue;
            found[n++] = who;
        }
        holders = new address[](n);
        for (uint256 i = 0; i < n; i++) holders[i] = found[i];
    }

    function _grantees(bytes32 ozRole) internal virtual returns (address[] memory accounts, bool complete) {
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = keccak256("RoleGranted(bytes32,address,address)");
        topics[1] = ozRole;
        try vm.eth_getLogs(0, vm.getBlockNumber(), target.oft, topics) returns (Vm.EthGetLogs[] memory logs) {
            accounts = new address[](logs.length);
            for (uint256 i = 0; i < logs.length; i++) accounts[i] = address(uint160(uint256(logs[i].topics[2])));
            complete = true;
        } catch {}
    }

    function _contains(address[] memory list, address who) internal pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == who) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------------------------------------
    // lanes and other chains
    // ---------------------------------------------------------------------------------------------

    function _peer(uint32 eid) internal view returns (bytes32) {
        (bool ok, bytes memory ret) = _read(target.oft, abi.encodeWithSignature("peers(uint32)", eid));
        require(ok && ret.length == 32, "could not read peers() on the OFT");
        return abi.decode(ret, (bytes32));
    }

    /// @dev Registry chains the target has a live peer for.
    function _liveLanes() internal view returns (string[] memory lanes) {
        string[] memory names = vm.parseJsonKeys(registry, "$");
        lanes = new string[](names.length);
        uint256 n;
        for (uint256 i = 0; i < names.length; i++) {
            if (_peer(_eidOf(names[i])) != bytes32(0)) lanes[n++] = names[i];
        }
        assembly {
            mstore(lanes, n)
        }
    }

    /// @dev Live peers that are not the OFT the registry lists for that endpoint id. Empty when there are none.
    function _unexpectedPeers() internal view returns (string memory found) {
        string[] memory names = vm.parseJsonKeys(registry, "$");
        for (uint32 eid = FIRST_EID; eid <= LAST_EID; eid++) {
            bytes32 peer = _peer(eid);
            if (peer != bytes32(0) && peer != _registryPeer(names, eid)) {
                found = string.concat(found, bytes(found).length == 0 ? "" : ", ", vm.toString(eid));
            }
        }
    }

    function _registryPeer(string[] memory names, uint32 eid) private view returns (bytes32) {
        for (uint256 i = 0; i < names.length; i++) {
            if (_eidOf(names[i]) != eid) continue;
            address oft = vm.parseJsonAddress(registry, string.concat(".", names[i], ".OFT"));
            return bytes32(uint256(uint160(oft)));
        }
        return bytes32(0);
    }

    /// @dev Latest state of another registry chain, read from WEETH_RPC_<chain> or the registry RPC_URL.
    function _callOther(string memory chain, address to, bytes memory data)
        internal
        view
        virtual
        returns (bytes memory)
    {
        (bool ok, bytes memory ret) = _ethCall(chain, address(0), to, data);
        require(ok, string.concat("could not read ", chain, ": set WEETH_RPC_", chain, " to a working RPC"));
        return ret;
    }

    /// @dev eth_call on a registry chain. `ok` is false for a revert and for an RPC failure alike. `_rpc` makes a
    /// raw static call to the cheatcode address, so view functions can use it.
    function _ethCall(string memory chain, address from, address to, bytes memory data)
        internal
        view
        returns (bool ok, bytes memory ret)
    {
        string memory params = string.concat(
            '[{"from":"', vm.toString(from), '","to":"', vm.toString(to), '","data":"', vm.toString(data), '"},"latest"]'
        );
        return _rpc(chain, "eth_call", params);
    }

    function _rpc(string memory chain, string memory method, string memory params)
        internal
        view
        returns (bool ok, bytes memory ret)
    {
        string memory registryRpc = vm.parseJsonString(registry, string.concat(".", chain, ".RPC_URL"));
        string memory rpc = vm.envOr(string.concat("WEETH_RPC_", chain), registryRpc);
        (ok, ret) = address(vm).staticcall(abi.encodeWithSignature("rpc(string,string,string)", rpc, method, params));
        if (ok) ret = abi.decode(ret, (bytes));
    }

    /// @dev Reads a number the RPC returned as hex.
    function _toUint(bytes memory data) internal pure returns (uint256 value) {
        require(data.length <= 32, "RPC number is too long");
        for (uint256 i = 0; i < data.length; i++) value = (value << 8) | uint8(data[i]);
    }

    /// @dev zkSync Era runs EraVM code, and forge cannot fork it. Every read of it goes to the RPC.
    function _isEraVm() internal view returns (bool) {
        return keccak256(bytes(target.chainId)) == keccak256("324");
    }

    function _read(address to, bytes memory data) internal view returns (bool, bytes memory) {
        return _isEraVm() ? _ethCall(target.name, address(0), to, data) : to.staticcall(data);
    }

    // ---------------------------------------------------------------------------------------------
    // small helpers
    // ---------------------------------------------------------------------------------------------

    function _staticBool(address to, bytes memory data) internal view returns (bool) {
        (bool ok, bytes memory ret) = _read(to, data);
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    function _staticAddress(address to, bytes memory data) internal view returns (address) {
        (bool ok, bytes memory ret) = to.staticcall(data);
        return ok && ret.length == 32 ? abi.decode(ret, (address)) : address(0);
    }

    function _outDir() internal view virtual returns (string memory) {
        return vm.envOr("OFT_CONTROLS_OUT", string("output/oft-controls"));
    }

    function _removeFile(string memory file) internal {
        if (vm.exists(file)) vm.removeFile(file);
    }

    /// @dev Writes a Safe Transaction Builder file with one call.
    function _writeSafeFile(string memory file, address safe, address to, bytes memory data) internal {
        string memory json = _getGnosisHeader(target.chainId, safe);
        json = string.concat(json, _getGnosisTransaction(addressToHex(to), iToHex(data), true));
        vm.writeJson(json, file);
        console.log("  wrote", file);
    }
}
