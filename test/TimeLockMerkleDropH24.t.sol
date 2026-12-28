// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH24} from "../src/TimeLockMerkleDropH24.sol";
import {TreeVault} from "./helpers/TreeVault.sol";

/// @dev Installed at the owner in one test so the nested sweep is itself authorized.
contract ReenteringOwner {
    bytes4 public callbackError;

    receive() external payable {
        TimeLockMerkleDropH24 vault = TimeLockMerkleDropH24(payable(msg.sender));
        try vault.sweepAfterExpiry(payable(address(this))) {
            revert("nested sweep succeeded");
        } catch (bytes memory reason) {
            callbackError = bytes4(reason);
        }
    }
}

contract TimeLockMerkleDropH24Test is TreeVault {
    uint64 private constant OPEN = 1798736400;
    uint64 private constant CLOSE = 1798822800;
    bytes32 private constant ROOT = 0xacfc730ed38a49899b4c65f3738ba955af3ca5774fa7c82504f51638c90220dc;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH24 private drop;
    TimeLockMerkleDropH24 private tree;
    uint256 private replacedRoots;
    address private alice;
    address payable private bob;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    function setUp() public {
        alice = makeAddr("Alice");
        bob = payable(makeAddr("Bob"));
        drop = new TimeLockMerkleDropH24();
        (tree, replacedRoots) = installTreeVault(makeAddr("TreeVault"));
    }

    function test_launchParameters() public view {
        assertEq(drop.DROP_HOUR(), 24);
        assertEq(drop.UNLOCK_AT(), OPEN);
        assertEq(drop.EXPIRES_AT(), CLOSE);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 1 days);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.symbol(), "TLMD24");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertEq(address(drop).balance, 0);
    }

    function test_constructorHasNoTimeGate() public {
        uint256[5] memory times = [uint256(0), OPEN, CLOSE - 1, CLOSE, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH24 fresh = new TimeLockMerkleDropH24{salt: bytes32(i)}();
            assertEq(fresh.owner(), OWNER);
            assertEq(fresh.isWindowOpen(), times[i] >= OPEN && times[i] < CLOSE);
            assertEq(address(fresh).codehash, address(drop).codehash);
        }
    }

    function test_treeVaultHarnessMatchesRealCode() public view {
        assertGt(replacedRoots, 0);
        assertEq(address(tree).code.length, address(drop).code.length);
        assertEq(tree.MERKLE_ROOT(), buildRoot());
        for (uint256 i; i < LEAVES; ++i) {
            assertTrue(tree.verifyLeaf(leafAt(i), proofAt(i)));
            assertFalse(drop.verifyLeaf(leafAt(i), proofAt(i)));
        }
    }

    function test_rootWithEmptyProofIsRejected() public {
        vm.warp(OPEN);
        // verifyLeaf mirrors MerkleProof.verify exactly as the brief words it.
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        _assertUnused(drop, 0);

        bytes32 treeRootValue = tree.MERKLE_ROOT();
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(7, treeRootValue, new bytes32[](0));
        _assertUnused(tree, 7);
        // The rightful claimant of index 7 is unaffected.
        vm.prank(bob);
        tree.claim(7, leafAt(7), proofAt(7));
        _assertRecord(tree, 7, bob, leafAt(7), OPEN);
    }

    function testFuzz_emptyProofAlwaysRejected(uint256 index, bytes32 leaf, address caller) public {
        vm.warp(OPEN);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnused(drop, index);
    }

    function test_oneSecondEarlyRevertsBeforeProofCheck() public {
        vm.warp(OPEN - 1);
        assertFalse(tree.isWindowOpen());
        assertTrue(tree.verifyLeaf(leafAt(0), proofAt(0)));
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        tree.claim(0, leafAt(0), proofAt(0));
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        tree.claim(0, bytes32(0), new bytes32[](0));
        _assertUnused(tree, 0);
    }

    function test_claimAtUnlockEmitsAndRecordsWithoutMovingETH() public {
        _fundTo(address(tree), 1 ether);
        vm.warp(OPEN);
        assertTrue(tree.isWindowOpen());
        _assertUnused(tree, 0);

        vm.expectEmit(true, true, true, true, address(tree));
        emit DropClaimed(24, 0, alice, leafAt(0), OPEN);
        vm.prank(alice);
        tree.claim(0, leafAt(0), proofAt(0));

        _assertRecord(tree, 0, alice, leafAt(0), OPEN);
        assertEq(address(tree).balance, 1 ether);
        assertEq(alice.balance, 0);
        assertEq(tree.totalSupply(), 0);
    }

    function test_lastSecondClaimAndExclusiveExpiry() public {
        vm.warp(CLOSE - 1);
        assertTrue(tree.isWindowOpen());
        vm.prank(bob);
        tree.claim(6, leafAt(6), proofAt(6));
        _assertRecord(tree, 6, bob, leafAt(6), CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(tree.isWindowOpen());
        assertTrue(tree.verifyLeaf(leafAt(5), proofAt(5)));
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        tree.claim(5, leafAt(5), proofAt(5));
        // Expiry also takes precedence over a duplicate and a bad proof.
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        tree.claim(6, bytes32(0), new bytes32[](0));
        _assertUnused(tree, 5);
        _assertRecord(tree, 6, bob, leafAt(6), CLOSE - 1);
    }

    function test_duplicatePrecedesProofCheckAndCannotOverwriteRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        tree.claim(3, leafAt(3), proofAt(3));
        vm.warp(OPEN + 1);
        vm.startPrank(bob);
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        tree.claim(3, leafAt(3), proofAt(3));
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        tree.claim(3, bytes32(0), new bytes32[](0));
        vm.stopPrank();
        _assertRecord(tree, 3, alice, leafAt(3), OPEN);
    }

    function test_invalidSiblingRevertsWithoutConsumingIndex() public {
        vm.warp(OPEN);
        bytes32[] memory proof = proofAt(1);
        proof[1] = keccak256("wrong sibling");
        assertFalse(tree.verifyLeaf(leafAt(1), proof));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(1, leafAt(1), proof);
        // A proof for another leaf does not verify this one.
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(1, leafAt(1), proofAt(2));
        _assertUnused(tree, 1);
        tree.claim(1, leafAt(1), proofAt(1));
        _assertRecord(tree, 1, address(this), leafAt(1), OPEN);
    }

    function test_bitmapWordsAreIndependent() public {
        vm.warp(OPEN);
        uint256[4] memory indices = [uint256(0), 255, 256, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            _assertUnused(tree, indices[i]);
            vm.prank(i % 2 == 0 ? alice : bob);
            tree.claim(indices[i], leafAt(i), proofAt(i));
        }
        for (uint256 i; i < indices.length; ++i) {
            _assertRecord(tree, indices[i], i % 2 == 0 ? alice : bob, leafAt(i), OPEN);
        }
        _assertUnused(tree, 1);
        _assertUnused(tree, 254);
        _assertUnused(tree, 257);
    }

    function testFuzz_claimPreservesOtherBits(uint256 index, uint64 offset, address claimant, uint8 which) public {
        vm.assume(claimant != address(0));
        uint256 l = which % LEAVES;
        uint64 timestamp = OPEN + (offset % 1 days);
        vm.warp(timestamp);
        assertTrue(tree.isWindowOpen());
        vm.prank(claimant);
        tree.claim(index, leafAt(l), proofAt(l));
        _assertUnused(tree, index ^ 1);
        _assertUnused(tree, index ^ 256);

        uint256 other = (l + 1) % LEAVES;
        tree.claim(index ^ 1, leafAt(other), proofAt(other));
        _assertRecord(tree, index ^ 1, address(this), leafAt(other), timestamp);
        _assertRecord(tree, index, claimant, leafAt(l), timestamp);
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        tree.claim(index, leafAt(l), proofAt(l));
    }

    function testFuzz_wrongLeafRejected(uint256 index, bytes32 leaf, uint8 which) public {
        uint256 l = which % LEAVES;
        vm.assume(leaf != leafAt(l));
        vm.warp(OPEN);
        assertFalse(tree.verifyLeaf(leaf, proofAt(l)));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(index, leaf, proofAt(l));
        _assertUnused(tree, index);
    }

    function testFuzz_outsideWindow(uint256 index, uint256 timestamp, uint8 which) public {
        uint256 l = which % LEAVES;
        vm.warp(timestamp % OPEN);
        assertFalse(tree.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        tree.claim(index, leafAt(l), proofAt(l));
        _assertUnused(tree, index);

        vm.warp(bound(timestamp, CLOSE, type(uint256).max));
        assertFalse(tree.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        tree.claim(index, leafAt(l), proofAt(l));
        _assertUnused(tree, index);
    }

    function test_claimRejectsPayment() public {
        vm.warp(OPEN);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool success,) = address(tree).call{value: 1 ether}(abi.encodeCall(tree.claim, (1, leafAt(1), proofAt(1))));
        assertFalse(success);
        _assertUnused(tree, 1);
        assertEq(alice.balance, 1 ether);
        assertEq(address(tree).balance, 0);
    }

    function test_ownerCannotSweepEarlyAndNonOwnerCannotSweepAtExpiry() public {
        _fund(2 ether);
        vm.warp(OPEN - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH24.SweepTooEarly.selector);
        drop.sweepAfterExpiry(bob);
        vm.warp(CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH24.SweepTooEarly.selector);
        drop.sweepAfterExpiry(bob);

        vm.warp(CLOSE);
        // This contract is the deployer. Deployment conveys no authority.
        vm.expectRevert(TimeLockMerkleDropH24.NotOwner.selector);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 2 ether);
        assertEq(bob.balance, 0);

        vm.expectEmit(true, false, false, true, address(drop));
        emit Swept(bob, 2 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 0);
        assertEq(bob.balance, 2 ether);
    }

    function test_failedSweepsPreserveBalanceAndOwnerCanRetry() public {
        _fund(1 ether);
        vm.warp(CLOSE + 1);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH24.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        // The test contract has no payable receiver.
        vm.expectRevert(TimeLockMerkleDropH24.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(address(drop).balance, 1 ether);
        drop.sweepAfterExpiry(bob);
        vm.stopPrank();
        assertEq(address(drop).balance, 0);
        assertEq(bob.balance, 1 ether);
    }

    function test_ownerCallbackCannotReenterSweep() public {
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.etch(OWNER, type(ReenteringOwner).runtimeCode);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(ReenteringOwner(payable(OWNER)).callbackError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_sweepLaterDepositsAndEmptyBalance(uint96 first, uint96 second, uint64 delay) public {
        _fund(first);
        vm.warp(uint256(CLOSE) + delay);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(bob.balance, first);
        assertEq(address(drop).balance, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(bob.balance, first);

        _fund(second);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(bob.balance, uint256(first) + second);
        assertEq(address(drop).balance, 0);
    }

    function _fund(uint256 amount) private {
        _fundTo(address(drop), amount);
    }

    function _fundTo(address vault, uint256 amount) private {
        vm.deal(address(this), amount);
        (bool success,) = vault.call{value: amount}("");
        assertTrue(success);
        assertEq(vault.balance, amount);
    }

    function _assertUnused(TimeLockMerkleDropH24 vault, uint256 index) private view {
        assertFalse(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(
        TimeLockMerkleDropH24 vault,
        uint256 index,
        address expectedClaimant,
        bytes32 expectedLeaf,
        uint64 expectedTime
    ) private view {
        assertTrue(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, expectedTime);
    }
}
