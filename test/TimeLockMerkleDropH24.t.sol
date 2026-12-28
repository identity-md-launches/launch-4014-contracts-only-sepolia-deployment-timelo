// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH24} from "../src/TimeLockMerkleDropH24.sol";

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

contract TimeLockMerkleDropH24Test is Test {
    uint64 private constant OPEN = 1798736400;
    uint64 private constant CLOSE = 1798822800;
    bytes32 private constant ROOT = 0xacfc730ed38a49899b4c65f3738ba955af3ca5774fa7c82504f51638c90220dc;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH24 private drop;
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

    function test_oneSecondEarlyRevertsBeforeProofCheck() public {
        vm.warp(OPEN - 1);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        drop.claim(0, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), new bytes32[](0));
        _assertUnused(0);
    }

    function test_claimAtUnlockEmitsAndRecordsWithoutMovingETH() public {
        _fund(1 ether);
        vm.warp(OPEN);
        assertTrue(drop.isWindowOpen());
        _assertUnused(0);

        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(24, 0, alice, ROOT, OPEN);
        vm.prank(alice);
        drop.claim(0, ROOT, new bytes32[](0));

        _assertRecord(0, alice, OPEN);
        assertEq(address(drop).balance, 1 ether);
        assertEq(alice.balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function test_lastSecondClaimAndExclusiveExpiry() public {
        vm.warp(CLOSE - 1);
        assertTrue(drop.isWindowOpen());
        vm.prank(bob);
        drop.claim(256, ROOT, new bytes32[](0));
        _assertRecord(256, bob, CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        drop.claim(257, ROOT, new bytes32[](0));
        // Expiry also takes precedence over a duplicate and a bad proof.
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        drop.claim(256, bytes32(0), new bytes32[](0));
        _assertUnused(257);
        _assertRecord(256, bob, CLOSE - 1);
    }

    function test_duplicatePrecedesProofCheckAndCannotOverwriteRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(24, ROOT, new bytes32[](0));
        vm.warp(OPEN + 1);
        vm.startPrank(bob);
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        drop.claim(24, ROOT, new bytes32[](0));
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        drop.claim(24, bytes32(0), new bytes32[](0));
        vm.stopPrank();
        _assertRecord(24, alice, OPEN);
    }

    function test_invalidSiblingRevertsWithoutConsumingIndex() public {
        vm.warp(OPEN);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("wrong sibling");
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        drop.claim(1, ROOT, proof);
        _assertUnused(1);
        drop.claim(1, ROOT, new bytes32[](0));
        _assertRecord(1, address(this), OPEN);
    }

    function test_rawProofCanBeReusedAcrossCallersAndBitmapWords() public {
        // OpenZeppelin folds no siblings for an empty proof, leaving the supplied root unchanged.
        vm.warp(OPEN);
        uint256[4] memory indices = [uint256(0), 255, 256, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            _assertUnused(indices[i]);
            vm.prank(i % 2 == 0 ? alice : bob);
            drop.claim(indices[i], ROOT, new bytes32[](0));
        }
        for (uint256 i; i < indices.length; ++i) {
            _assertRecord(indices[i], i % 2 == 0 ? alice : bob, OPEN);
        }
        _assertUnused(1);
        _assertUnused(254);
        _assertUnused(257);
    }

    function testFuzz_claimPreservesOtherBits(uint256 index, uint64 offset, address claimant) public {
        vm.assume(claimant != address(0));
        uint64 timestamp = OPEN + (offset % 1 days);
        vm.warp(timestamp);
        assertTrue(drop.isWindowOpen());
        vm.prank(claimant);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnused(index ^ 1);
        _assertUnused(index ^ 256);

        drop.claim(index ^ 1, ROOT, new bytes32[](0));
        _assertRecord(index ^ 1, address(this), timestamp);
        _assertRecord(index, claimant, timestamp);
        vm.expectRevert(TimeLockMerkleDropH24.AlreadyClaimed.selector);
        drop.claim(index, ROOT, new bytes32[](0));
    }

    function testFuzz_wrongLeafWithEmptyProof(uint256 index, bytes32 leaf) public {
        vm.assume(leaf != ROOT);
        vm.warp(OPEN);
        assertFalse(drop.verifyLeaf(leaf, new bytes32[](0)));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnused(index);
    }

    function testFuzz_outsideWindow(uint256 index, uint256 timestamp) public {
        vm.warp(timestamp % OPEN);
        assertFalse(drop.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH24.NotYetUnlocked.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnused(index);

        vm.warp(bound(timestamp, CLOSE, type(uint256).max));
        assertFalse(drop.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH24.DropExpired.selector);
        drop.claim(index, ROOT, new bytes32[](0));
        _assertUnused(index);
    }

    function test_claimRejectsPayment() public {
        vm.warp(OPEN);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool success,) = address(drop).call{value: 1 ether}(abi.encodeCall(drop.claim, (1, ROOT, new bytes32[](0))));
        assertFalse(success);
        _assertUnused(1);
        assertEq(alice.balance, 1 ether);
        assertEq(address(drop).balance, 0);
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
        vm.deal(address(this), amount);
        (bool success,) = address(drop).call{value: amount}("");
        assertTrue(success);
        assertEq(address(drop).balance, amount);
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(uint256 index, address expectedClaimant, uint64 expectedTime) private view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, expectedTime);
    }
}
