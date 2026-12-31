// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

/// @title LanePause
/// @notice Per-endpoint-ID pause for an OFT, checked on send and on receive.
/// @dev The inheriting contract gates `_setLanePaused` with its own roles.
abstract contract LanePause {
    /// @custom:storage-location erc7201:etherfi.storage.LanePause
    struct LanePauseStorage {
        mapping(uint32 eid => bool paused) paused;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.LanePause")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LANE_PAUSE_STORAGE_LOCATION =
        0x577f33f768867bf7be7ab5578f7e38d2935e0b65c888fda3acd8a5012107ba00;

    event LanePauseSet(uint32 indexed eid, bool paused);

    error LanePaused(uint32 eid);
    error LanePauseUnchanged(uint32 eid, bool paused);

    function isLanePaused(uint32 _eid) public view returns (bool) {
        return _getLanePauseStorage().paused[_eid];
    }

    function _setLanePaused(uint32 _eid, bool _paused) internal {
        LanePauseStorage storage $ = _getLanePauseStorage();
        if ($.paused[_eid] == _paused) revert LanePauseUnchanged(_eid, _paused);
        $.paused[_eid] = _paused;
        emit LanePauseSet(_eid, _paused);
    }

    function _requireLaneNotPaused(uint32 _eid) internal view {
        if (_getLanePauseStorage().paused[_eid]) revert LanePaused(_eid);
    }

    function _getLanePauseStorage() private pure returns (LanePauseStorage storage $) {
        assembly {
            $.slot := LANE_PAUSE_STORAGE_LOCATION
        }
    }
}
