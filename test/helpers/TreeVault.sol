// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {TimeLockMerkleDropH24} from "../../src/TimeLockMerkleDropH24.sol";

/// @dev Builds an 8-leaf sorted-pair Merkle tree and installs the vault's own runtime bytecode with
/// MERKLE_ROOT replaced by that tree's root, so tests can exercise real nonempty proofs.
abstract contract TreeVault is Test {
    bytes32 internal constant REAL_ROOT = 0xacfc730ed38a49899b4c65f3738ba955af3ca5774fa7c82504f51638c90220dc;
    uint256 internal constant LEAVES = 8;

    function leafAt(uint256 i) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(i, address(uint160(0x1000 + i))))));
    }

    /// @dev Root of the 8-leaf tree built from leafAt(0..7).
    function buildRoot() internal pure returns (bytes32) {
        bytes32[] memory level = new bytes32[](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            level[i] = leafAt(i);
        }
        while (level.length > 1) {
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i; i < next.length; ++i) {
                next[i] = Hashes.commutativeKeccak256(level[2 * i], level[2 * i + 1]);
            }
            level = next;
        }
        return level[0];
    }

    /// @dev Leaf-to-root sibling path for leaf `index` (three siblings).
    function proofAt(uint256 index) internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](3);
        bytes32[] memory level = new bytes32[](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            level[i] = leafAt(i);
        }
        uint256 pos = index;
        uint256 depth;
        while (level.length > 1) {
            proof[depth++] = level[pos ^ 1];
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i; i < next.length; ++i) {
                next[i] = Hashes.commutativeKeccak256(level[2 * i], level[2 * i + 1]);
            }
            level = next;
            pos >>= 1;
        }
    }

    /// @dev Deploys the real vault, copies its runtime code with every copy of the root swapped, and
    /// installs it at `at`. Returns the number of root copies replaced.
    function installTreeVault(address at) internal returns (TimeLockMerkleDropH24 vault, uint256 replaced) {
        TimeLockMerkleDropH24 real = new TimeLockMerkleDropH24();
        bytes memory code = address(real).code;
        bytes32 root = buildRoot();
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == REAL_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), root)
                }
                ++replaced;
                i += 31;
            }
        }
        vm.etch(at, code);
        vault = TimeLockMerkleDropH24(payable(at));
    }
}
