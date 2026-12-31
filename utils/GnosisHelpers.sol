// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "forge-std/Test.sol";

import "@openzeppelin/contracts/utils/Strings.sol";


contract GnosisHelpers is Test {

    /**
     * @dev Simulations the execution of a gnosis transaction bundle on the current fork
     * @param transactionPath The path to the transaction bundle json file
     * @param sender The address of the gnosis safe that will execute the transaction
     */
    function executeGnosisTransactionBundle(string memory transactionPath, address sender) public {
        string memory json = vm.readFile(transactionPath);
        for (uint256 i = 0; vm.keyExistsJson(json, string.concat(".transactions[", Strings.toString(i), "]")); i++) {
            address to = vm.parseJsonAddress(json, string.concat(string.concat(".transactions[", Strings.toString(i)), "].to"));
            uint256 value = vm.parseJsonUint(json, string.concat(string.concat(".transactions[", Strings.toString(i)), "].value"));
            bytes memory data = vm.parseJsonBytes(json, string.concat(string.concat(".transactions[", Strings.toString(i)), "].data"));

            _prankFunded(sender);
            (bool success,) = address(to).call{value: value}(data);
            require(success, "Transaction failed");
        }
    }

    /// @dev Pranks the next call. A forge 1.8.3 script charges the gas of each call to its caller on Base and OP and
    /// reverts when the caller cannot pay, so a simulated caller needs a balance. A Safe usually holds none.
    function _prankFunded(address from) internal {
        if (from.balance < 1 ether) vm.deal(from, 1 ether);
        vm.prank(from);
    }

    // Get the gnosis transaction header
     function _getGnosisHeader(string memory chainId, address safeAddress) internal pure returns (string memory) {
        return string.concat('{"chainId":"', chainId, '","safeAddress":"', addressToHex(safeAddress), '","meta": { "txBuilderVersion": "1.16.5" }, "transactions": [');
    }

    // Create a gnosis transaction
    // ether sent value is always 0 for our usecase
    function _getGnosisTransaction(string memory to, string memory data, bool isLast) internal pure returns (string memory) {
        string memory suffix = isLast ? ']}' : ',';
        return string.concat('{"to":"', to, '","value":"0","data":"', data, '"}', suffix);
    }

    // Helper function to convert bytes to hex strings 
    // soldity encodes returns a bytes object and this must be converted to a hex string to be used in gnosis transactions
    function iToHex(bytes memory buffer) public pure returns (string memory) {
        // Fixed buffer size for hexadecimal convertion
        bytes memory converted = new bytes(buffer.length * 2);

        bytes memory _base = "0123456789abcdef";

        for (uint256 i = 0; i < buffer.length; i++) {
            converted[i * 2] = _base[uint8(buffer[i]) / _base.length];
            converted[i * 2 + 1] = _base[uint8(buffer[i]) % _base.length];
        }

        return string(abi.encodePacked("0x", converted));
    }

    // Helper function to convert an address to a hex string of the bytes
    function addressToHex(address addr) public pure returns (string memory) {
        return iToHex(abi.encodePacked(addr));
    }

    address constant timelock = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    bytes32 constant predecessor = 0x0000000000000000000000000000000000000000000000000000000000000000;
    bytes32 constant salt = 0x0000000000000000000000000000000000000000000000000000000000000000;
    // 10 days on the L1 upgrade timelock above, 3 days on the L2 timelocks
    uint256 constant L1_TIMELOCK_DELAY = 864000;
    uint256 constant L2_TIMELOCK_DELAY = 259200;

    // Generates the schedule transaction for a gnosis safe
    function _getGnosisScheduleTransaction(address to, bytes memory data, bool isLasts) internal pure returns (string memory) {

        string memory timelockAddressHex = iToHex(abi.encodePacked(address(timelock)));
        string memory scheduleTransactionData = iToHex(abi.encodeWithSignature("schedule(address,uint256,bytes,bytes32,bytes32,uint256)", to, 0, data, predecessor, salt, L1_TIMELOCK_DELAY));

        return _getGnosisTransaction(timelockAddressHex, scheduleTransactionData, isLasts);
    }

    function _getGnosisExecuteTransaction(address to, bytes memory data, bool isLasts) internal pure returns (string memory) {

        string memory timelockAddressHex = iToHex(abi.encodePacked(address(timelock)));
        string memory executeTransactionData = iToHex(abi.encodeWithSignature("execute(address,uint256,bytes,bytes32,bytes32)", to, 0, data, predecessor, salt));

        return _getGnosisTransaction(timelockAddressHex, executeTransactionData, isLasts);
    }

    function _getGnosisScheduleTransaction(address timelockAddr, address to, bytes memory data, bool isLast) internal pure returns (string memory) {
        string memory timelockAddressHex = iToHex(abi.encodePacked(timelockAddr));
        string memory scheduleData = iToHex(abi.encodeWithSignature("schedule(address,uint256,bytes,bytes32,bytes32,uint256)", to, 0, data, predecessor, salt, L2_TIMELOCK_DELAY));
        return _getGnosisTransaction(timelockAddressHex, scheduleData, isLast);
    }

    function _getGnosisExecuteTransaction(address timelockAddr, address to, bytes memory data, bool isLast) internal pure returns (string memory) {
        string memory timelockAddressHex = iToHex(abi.encodePacked(timelockAddr));
        string memory executeData = iToHex(abi.encodeWithSignature("execute(address,uint256,bytes,bytes32,bytes32)", to, 0, data, predecessor, salt));
        return _getGnosisTransaction(timelockAddressHex, executeData, isLast);
    }

}
