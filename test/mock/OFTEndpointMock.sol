// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {MessagingParams, MessagingFee, MessagingReceipt, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title OFTEndpointMock
 * @dev Endpoint mock that accepts OFT sends and records the last message, so unit tests can run
 * the full `send` path without LayerZero libraries. It also records the last clear, nilify or burn
 * call and keeps the OApp's send and receive libraries. Like EndpointV2 it reverts when a library is set to its
 * current value and keeps the previous receive library for the grace period. It accepts these calls only from the
 * OApp itself, except the grace period, which the delegate can change too.
 */
contract OFTEndpointMock {
    struct Timeout {
        address lib;
        uint256 expiry;
    }

    uint32 public immutable eid;
    uint256 public constant NATIVE_FEE = 0.001 ether;

    uint64 public nonce;
    uint32 public lastDstEid;
    bytes public lastMessage;
    bytes public lastChannelCall;
    address public constant DEFAULT_LIBRARY = address(0xDEF);
    mapping(uint32 => address) internal sendLibrary;
    mapping(uint32 => address) internal receiveLibrary;
    uint256 public lastGracePeriod;
    mapping(address oapp => mapping(uint32 => Timeout)) public receiveLibraryTimeout;
    uint256 public libraryCalls;

    mapping(address oapp => address) public delegates;
    address public blockedLibrary;

    address public lastComposeTo;
    bytes public lastComposeMessage;

    error Unauthorized();
    error LZ_SameValue();

    constructor(uint32 _eid) {
        eid = _eid;
    }

    function setDelegate(address _delegate) external {
        delegates[msg.sender] = _delegate;
    }

    function setBlockedLibrary(address _lib) external {
        blockedLibrary = _lib;
    }

    function quote(MessagingParams calldata, address) external pure returns (MessagingFee memory) {
        return MessagingFee(NATIVE_FEE, 0);
    }

    function send(MessagingParams calldata _params, address) external payable returns (MessagingReceipt memory) {
        nonce++;
        lastDstEid = _params.dstEid;
        lastMessage = _params.message;
        return MessagingReceipt(keccak256(abi.encode(nonce, _params.message)), nonce, MessagingFee(msg.value, 0));
    }

    function sendCompose(address _to, bytes32, uint16, bytes calldata _message) external {
        lastComposeTo = _to;
        lastComposeMessage = _message;
    }

    function clear(address _oapp, Origin calldata, bytes32, bytes calldata) external {
        _record(_oapp);
    }

    function nilify(address _oapp, uint32, bytes32, uint64, bytes32) external {
        _record(_oapp);
    }

    function burn(address _oapp, uint32, bytes32, uint64, bytes32) external {
        _record(_oapp);
    }

    function setSendLibrary(address _oapp, uint32 _eid, address _lib) external {
        if (msg.sender != _oapp) revert Unauthorized();
        if (sendLibrary[_eid] == _lib) revert LZ_SameValue();
        sendLibrary[_eid] = _lib;
        libraryCalls++;
    }

    function setReceiveLibrary(address _oapp, uint32 _eid, address _lib, uint256 _gracePeriod) external {
        if (msg.sender != _oapp) revert Unauthorized();
        if (receiveLibrary[_eid] == _lib) revert LZ_SameValue();
        if (_gracePeriod == 0) delete receiveLibraryTimeout[_oapp][_eid];
        else receiveLibraryTimeout[_oapp][_eid] = Timeout(receiveLibrary[_eid], block.number + _gracePeriod);
        receiveLibrary[_eid] = _lib;
        lastGracePeriod = _gracePeriod;
        libraryCalls++;
    }

    function setReceiveLibraryTimeout(address _oapp, uint32 _eid, address _lib, uint256 _expiry) external {
        if (msg.sender != _oapp && msg.sender != delegates[_oapp]) revert Unauthorized();
        if (_expiry == 0) delete receiveLibraryTimeout[_oapp][_eid];
        else receiveLibraryTimeout[_oapp][_eid] = Timeout(_lib, _expiry);
    }

    function isDefaultSendLibrary(address, uint32 _eid) external view returns (bool) {
        return sendLibrary[_eid] == address(0);
    }

    function getSendLibrary(address, uint32 _eid) external view returns (address) {
        return sendLibrary[_eid] == address(0) ? DEFAULT_LIBRARY : sendLibrary[_eid];
    }

    function getReceiveLibrary(address, uint32 _eid) external view returns (address, bool) {
        return receiveLibrary[_eid] == address(0) ? (DEFAULT_LIBRARY, true) : (receiveLibrary[_eid], false);
    }

    function _record(address _oapp) internal {
        if (msg.sender != _oapp) revert Unauthorized();
        lastChannelCall = msg.data;
    }
}
