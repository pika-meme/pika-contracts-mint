// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { PikaMintFactory } from "../../src/PikaMintFactory.sol";
import { PikaMintToken } from "../../src/PikaMintToken.sol";
import { PikaMintSeed } from "../../src/PikaMintSeed.sol";
import { LaunchParams } from "../../src/interfaces/IPikaMintLaunch.sol";

/// @notice Creates launches the way the website does: the platform's signer signs the creator, the salt, the name,
///         the symbol and the parameters, and the creator calls the factory.
abstract contract MintCreate is Test {
    uint256 private saltNonce;

    function _createLaunch(PikaMintFactory factory, uint256 key, LaunchParams memory p)
        internal
        returns (PikaMintToken token, PikaMintSeed seed)
    {
        return _createLaunchAs(factory, key, makeAddr("creator"), p);
    }

    function _createLaunchAs(PikaMintFactory factory, uint256 key, address creator, LaunchParams memory p)
        internal
        returns (PikaMintToken token, PikaMintSeed seed)
    {
        bytes32 salt = _nextSalt();
        bytes memory sig = _signCreate(factory, key, creator, salt, "Mint Launch", "MLT", p, block.timestamp);
        vm.prank(creator);
        (address t, address s) = factory.createLaunch("Mint Launch", "MLT", p, salt, block.timestamp, sig);
        return (PikaMintToken(t), PikaMintSeed(s));
    }

    /// @dev A creation the factory refuses with `err`.
    function _expectCreateReverts(
        PikaMintFactory factory,
        uint256 key,
        address creator,
        LaunchParams memory p,
        bytes memory err
    ) internal {
        bytes32 salt = _nextSalt();
        bytes memory sig = _signCreate(factory, key, creator, salt, "Mint Launch", "MLT", p, block.timestamp);
        vm.prank(creator);
        vm.expectRevert(err);
        factory.createLaunch("Mint Launch", "MLT", p, salt, block.timestamp, sig);
    }

    function _nextSalt() internal returns (bytes32) {
        return keccak256(abi.encode("mint test salt", ++saltNonce));
    }

    function _signCreate(
        PikaMintFactory factory,
        uint256 key,
        address creator,
        bytes32 salt,
        string memory name,
        string memory symbol,
        LaunchParams memory p,
        uint256 deadline
    ) internal view returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaMintFactory"),
                keccak256("1"),
                block.chainid,
                address(factory)
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(factory.CREATE_TYPEHASH(), creator, salt, keccak256(abi.encode(name, symbol, p)), deadline)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }
}
