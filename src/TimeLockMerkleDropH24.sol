// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";

/// @title TimeLockMerkleDropH24
/// @notice Records the first claim per index for Hour 24 of the cee.wtf Secret Santa drop.
/// @dev The supplied leaf is independent of the index and caller. A record conveys no payout rights.
contract TimeLockMerkleDropH24 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    uint8 public constant DROP_HOUR = 24;
    uint64 public constant UNLOCK_AT = 1798736400;
    uint64 public constant EXPIRES_AT = 1798822800;
    bytes32 public constant MERKLE_ROOT = 0xacfc730ed38a49899b4c65f3738ba955af3ca5774fa7c82504f51638c90220dc;

    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    BitMaps.BitMap private _claimed;
    mapping(uint256 index => ClaimRecord) private _records;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotOwner();
    error SweepTooEarly();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    /// @notice Accept optional native ETH. Claims never spend the balance.
    receive() external payable {}

    /// @notice The fixed launch owner can only sweep after expiry.
    function owner() public pure returns (address) {
        return 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    }

    function symbol() external pure returns (string memory) {
        return "TLMD24";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimed.get(index);
    }

    /// @notice Unclaimed indices return the default all-zero record.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Checks the raw leaf at any time. An empty proof succeeds exactly when leaf equals MERKLE_ROOT.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice Record the caller at an unused index during the 24-hour window.
    /// @dev Requires a nonempty proof: a tree with a single leaf equal to the root cannot be claimed.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        // An empty proof would accept the public root itself as a leaf, so claims need at least one sibling.
        if (proof.length == 0 || !verifyLeaf(leaf, proof)) revert InvalidProof();

        // The exclusive upper bound EXPIRES_AT fits in uint64.
        uint64 claimedAt = uint64(block.timestamp);
        _claimed.set(index);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Send the full native balance after expiry. An empty vault needs no interaction.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != owner()) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert SweepTooEarly();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) return;

        emit Swept(to, amount);
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
    }
}
