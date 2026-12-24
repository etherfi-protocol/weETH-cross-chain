// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {MessagingParams, MessagingFee, MessagingReceipt, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title OFTEndpointMock
 * @dev Endpoint mock that accepts OFT sends and records the last message, so unit tests can run
 * the full `send` path without LayerZero libraries. It also records the last skip, clear, nilify or burn
 * call, and the last send or receive library change, and like EndpointV2 accepts them only from the OApp
 * itself.
 */
contract OFTEndpointMock {
    uint32 public immutable eid;
    uint256 public constant NATIVE_FEE = 0.001 ether;

    uint64 public nonce;
    uint32 public lastDstEid;
    bytes public lastMessage;
    bytes public lastChannelCall;
    bytes public lastSendLibraryCall;
    bytes public lastReceiveLibraryCall;

    address public lastComposeTo;
    bytes public lastComposeMessage;

    error Unauthorized();

    constructor(uint32 _eid) {
        eid = _eid;
    }

    function setDelegate(address) external {}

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

    function skip(address _oapp, uint32, bytes32, uint64) external {
        _record(_oapp);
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

    function setSendLibrary(address _oapp, uint32, address) external {
        if (msg.sender != _oapp) revert Unauthorized();
        lastSendLibraryCall = msg.data;
    }

    function setReceiveLibrary(address _oapp, uint32, address, uint256) external {
        if (msg.sender != _oapp) revert Unauthorized();
        lastReceiveLibraryCall = msg.data;
    }

    function _record(address _oapp) internal {
        if (msg.sender != _oapp) revert Unauthorized();
        lastChannelCall = msg.data;
    }
}
