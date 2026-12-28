// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH24} from "../src/TimeLockMerkleDropH24.sol";
import {TreeVault} from "./helpers/TreeVault.sol";
import {WalletGas} from "./helpers/WalletGas.sol";
import {Bouncer} from "./helpers/DropHandler.sol";

/// @dev A recipient whose receive hook needs far more gas than a plain transfer.
contract LedgerRecipient {
    uint256[] public entries;

    event Booked(uint256 amount);

    receive() external payable {
        for (uint256 i; i < 10; ++i) {
            entries.push(msg.value);
        }
        emit Booked(msg.value);
    }
}

/// @dev Calls sweep again from its hook and lets the failure bubble up.
contract GreedyRecipient {
    receive() external payable {
        TimeLockMerkleDropH24(payable(msg.sender)).sweepAfterExpiry(payable(address(this)));
    }
}

/// @dev Tries to claim from inside a sweep and keeps the error it got.
contract ClaimingRecipient {
    bytes4 public claimError;

    receive() external payable {
        bytes32[] memory proof = new bytes32[](1);
        try TimeLockMerkleDropH24(payable(msg.sender)).claim(0, bytes32(0), proof) {
            claimError = bytes4(0);
        } catch (bytes memory reason) {
            claimError = bytes4(reason);
        }
    }
}

/// @dev Uses all the gas it is given.
contract GasBurner {
    receive() external payable {
        assembly ("memory-safe") {
            invalid()
        }
    }
}

/// @notice Inputs beside the ordinary path. `drop` carries the launch bytecode and the real root;
/// `tree` is the same bytecode over a test tree, because no real leaf is public yet.
contract TimeLockMerkleDropH24EdgeTest is TreeVault, WalletGas {
    uint64 private constant OPEN = 1798736400;
    uint64 private constant CLOSE = 1798822800;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH24 private drop;
    TimeLockMerkleDropH24 private tree;
    address private claimant = makeAddr("claimant");
    address payable private payee = payable(makeAddr("payee"));

    function setUp() public {
        drop = new TimeLockMerkleDropH24();
        (tree,) = installTreeVault(makeAddr("EdgeVault"));
    }

    // ---- the launch bytecode itself ----

    function test_realVaultGatesAtEachExactBoundary() public {
        bytes32[] memory proof = new bytes32[](1);
        uint256[4] memory times = [uint256(OPEN) - 1, OPEN, uint256(CLOSE) - 1, CLOSE];
        bytes4[4] memory errors = [
            TimeLockMerkleDropH24.NotYetUnlocked.selector,
            TimeLockMerkleDropH24.InvalidProof.selector,
            TimeLockMerkleDropH24.InvalidProof.selector,
            TimeLockMerkleDropH24.DropExpired.selector
        ];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(drop.isWindowOpen(), i == 1 || i == 2);
            vm.expectRevert(errors[i]);
            drop.claim(0, bytes32(0), proof);
        }
        assertFalse(drop.isClaimed(0));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_realVaultRejectsInventedProofs(uint256 index, bytes32 leaf, bytes32[] memory proof) public {
        vm.assume(proof.length != 0 || leaf != REAL_ROOT);
        vm.warp(OPEN);
        assertFalse(drop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    /// @dev Swapping the root changed nothing else: outside those bytes both vaults run the same code.
    function test_treeVaultDiffersOnlyInTheRoot() public view {
        bytes memory a = address(drop).code;
        bytes memory b = address(tree).code;
        assertEq(a.length, b.length);
        uint256 different;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) ++different;
        }
        assertGt(different, 0);
        assertLe(different, 64);
    }

    // ---- proofs ----

    /// @dev Flips one bit of the leaf or of one sibling: every such proof must fail.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneFlippedBitBreaksAProof(uint256 which, uint256 word, uint8 bit) public {
        which = bound(which, 0, LEAVES - 1);
        word = bound(word, 0, 3);
        bytes32 leaf = leafAt(which);
        bytes32[] memory proof = proofAt(which);
        bytes32 flip = bytes32(uint256(1) << bit);
        if (word == 3) leaf ^= flip;
        else proof[word] ^= flip;

        vm.warp(OPEN);
        assertFalse(tree.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(which, leaf, proof);
        assertFalse(tree.isClaimed(which));
        // The untouched proof still works at the same index.
        tree.claim(which, leafAt(which), proofAt(which));
        assertTrue(tree.isClaimed(which));
    }

    function test_shortLongAndReorderedProofsFail() public {
        bytes32[] memory full = proofAt(5);
        bytes32[] memory short_ = new bytes32[](2);
        (short_[0], short_[1]) = (full[0], full[1]);
        bytes32[] memory long = new bytes32[](4);
        (long[0], long[1], long[2]) = (full[0], full[1], full[2]);
        bytes32[] memory swapped = new bytes32[](3);
        (swapped[0], swapped[1], swapped[2]) = (full[1], full[0], full[2]);

        vm.warp(OPEN);
        _expectInvalid(leafAt(5), short_);
        _expectInvalid(leafAt(5), long);
        _expectInvalid(leafAt(5), swapped);
        _expectInvalid(bytes32(0), full);
        _expectInvalid(leafAt(5), new bytes32[](256));
    }

    function test_truncatedCalldataIsRefused() public {
        vm.warp(OPEN);
        bytes memory data = abi.encodeCall(tree.claim, (0, leafAt(0), proofAt(0)));
        assembly ("memory-safe") {
            mstore(data, sub(mload(data), 1)) // the last sibling loses its last byte
        }
        (bool ok,) = address(tree).call(data);
        assertFalse(ok);
        // A proof length no calldata could back.
        (ok,) = address(tree)
            .call(
                abi.encodePacked(tree.claim.selector, uint256(0), leafAt(0), uint256(96), type(uint256).max, bytes32(0))
            );
        assertFalse(ok);
        assertFalse(tree.isClaimed(0));
    }

    // ---- storage ----

    /// @dev Neighbouring indices share one bitmap word: the second claim writes the same word plus
    /// its own two record slots, and an index 256 away writes a different word.
    function test_claimedBitsArePacked() public {
        vm.warp(OPEN);
        bytes32[] memory first = _slotsWrittenByClaim(0);
        bytes32[] memory neighbour = _slotsWrittenByClaim(255);
        bytes32[] memory nextWord = _slotsWrittenByClaim(256);
        assertEq(first.length, 3);
        assertEq(neighbour.length, 3);
        assertEq(nextWord.length, 3);
        assertEq(_shared(first, neighbour), 1);
        assertEq(_shared(first, nextWord), 0);
        assertEq(_shared(neighbour, nextWord), 0);
    }

    function test_recordsOutliveExpiryAndSweeps() public {
        vm.warp(CLOSE - 1);
        vm.prank(claimant);
        tree.claim(type(uint256).max, leafAt(2), proofAt(2));
        vm.deal(address(tree), 1 ether);
        vm.warp(CLOSE + 3650 days);
        vm.prank(OWNER);
        tree.sweepAfterExpiry(payee);
        assertTrue(tree.isClaimed(type(uint256).max));
        (address who, bytes32 leaf, uint64 at) = tree.claimRecord(type(uint256).max);
        assertEq(who, claimant);
        assertEq(leaf, leafAt(2));
        assertEq(at, CLOSE - 1);
    }

    // ---- sweep gating ----

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_onlyOwnerAndOnlyAfterExpiry(address caller, uint256 early, uint256 late) public {
        if (caller == OWNER) caller = claimant;
        early = bound(early, 0, CLOSE - 1);
        late = bound(late, CLOSE, type(uint256).max);
        vm.deal(address(drop), 1 ether);

        vm.warp(early);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH24.SweepTooEarly.selector);
        drop.sweepAfterExpiry(payee);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH24.NotOwner.selector);
        drop.sweepAfterExpiry(payable(caller));

        vm.warp(late);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH24.NotOwner.selector);
        drop.sweepAfterExpiry(payable(caller));
        assertEq(address(drop).balance, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payee);
        assertEq(address(drop).balance, 0);
        assertEq(payee.balance, 1 ether);
    }

    function test_uncaughtReentryAndGasBurnersLoseNothing() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(CLOSE);
        address payable[2] memory hostile = [payable(address(new GreedyRecipient())), payable(address(new GasBurner()))];
        for (uint256 i; i < hostile.length; ++i) {
            vm.prank(OWNER);
            vm.expectRevert(TimeLockMerkleDropH24.SweepFailed.selector);
            drop.sweepAfterExpiry{gas: 1_000_000}(hostile[i]);
            assertEq(address(drop).balance, 1 ether);
            assertEq(hostile[i].balance, 0);
        }
        // The guard was released, so the owner can go on to a sane recipient.
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payee);
        assertEq(payee.balance, 1 ether);
    }

    function test_noClaimFromInsideASweep() public {
        ClaimingRecipient recipient = new ClaimingRecipient();
        vm.deal(address(tree), 1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        tree.sweepAfterExpiry(payable(address(recipient)));
        assertEq(recipient.claimError(), TimeLockMerkleDropH24.DropExpired.selector);
        assertFalse(tree.isClaimed(0));
        assertEq(address(recipient).balance, 1 ether);
    }

    function test_etherReturnedDuringASweepCanBeSweptAgain() public {
        address payable bouncer = payable(address(new Bouncer()));
        vm.deal(address(drop), 3);
        vm.warp(CLOSE);
        vm.startPrank(OWNER);
        drop.sweepAfterExpiry(bouncer);
        assertEq(address(drop).balance, 1);
        assertEq(bouncer.balance, 2);
        drop.sweepAfterExpiry(payee);
        vm.stopPrank();
        assertEq(address(drop).balance, 0);
        assertEq(payee.balance, 1);
    }

    // ---- surface ----

    function test_noTokenAdminOrUpgradeEntryPoints() public {
        bytes[12] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("transferOwnership(address)", OWNER),
            abi.encodeWithSignature("renounceOwnership()"),
            abi.encodeWithSignature("mint(address,uint256)", OWNER, 1),
            abi.encodeWithSignature("transfer(address,uint256)", OWNER, 0),
            abi.encodeWithSignature("approve(address,uint256)", OWNER, 0),
            abi.encodeWithSignature("upgradeTo(address)", OWNER),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", OWNER, ""),
            abi.encodeWithSignature("initialize()"),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0)),
            abi.encodeWithSignature("withdraw()")
        ];
        vm.warp(CLOSE);
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(drop).call(calls[i]);
            assertFalse(ok);
        }
    }

    function test_onlyBareTransfersCanAddEther() public {
        vm.deal(address(this), 3 ether);
        vm.warp(CLOSE);
        (bool ok,) = address(drop).call{value: 1 ether}(hex"01");
        assertFalse(ok);
        vm.deal(OWNER, 1 ether);
        vm.prank(OWNER);
        (ok,) = address(drop).call{value: 1 ether}(abi.encodeCall(drop.sweepAfterExpiry, (payee)));
        assertFalse(ok);
        assertEq(address(drop).balance, 0);
        // A 2,300 gas stipend is enough for a deposit.
        payable(address(drop)).transfer(1 ether);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_constructorTakesNoEther() public {
        bytes memory code = type(TimeLockMerkleDropH24).creationCode;
        vm.deal(address(this), 1);
        address made;
        assembly ("memory-safe") {
            made := create(1, add(code, 32), mload(code))
        }
        assertEq(made, address(0));
        assembly ("memory-safe") {
            made := create(0, add(code, 32), mload(code))
        }
        assertGt(made.code.length, 0);
    }

    // ---- the gas a wallet sends ----

    /// @dev A sweep forwards gas to its recipient and looks at whether that call failed, so it must not
    /// pass with the transfer skipped at the lowest gas limit that does not revert.
    function test_sweepPaysAtAWalletsGas() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(CLOSE);
        bytes memory toAccount = abi.encodeCall(drop.sweepAfterExpiry, (payee));
        bytes memory toLedger = abi.encodeCall(drop.sweepAfterExpiry, (payable(address(new LedgerRecipient()))));
        assertSameAtWalletGas(OWNER, address(drop), toAccount);
        assertSameAtWalletGas(OWNER, address(drop), toLedger);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_claimRecordsAtAWalletsGas() public {
        vm.warp(OPEN);
        assertSameAtWalletGas(claimant, address(tree), abi.encodeCall(tree.claim, (0, leafAt(0), proofAt(0))));
    }

    /// @dev Whatever gas a sweep gets, it pays in full or reverts with the balance untouched.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_sweepIsAllOrNothingAtAnyGas(uint256 gasLimit) public {
        LedgerRecipient ledger = new LedgerRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(CLOSE);
        gasLimit = bound(gasLimit, 0, 500_000);
        vm.prank(OWNER);
        (bool ok,) =
            address(drop).call{gas: gasLimit}(abi.encodeCall(drop.sweepAfterExpiry, (payable(address(ledger)))));
        assertEq(address(ledger).balance, ok ? 1 ether : 0);
        assertEq(address(drop).balance, ok ? 0 : 1 ether);
        if (ok) assertEq(ledger.entries(9), 1 ether);
    }

    // ---- helpers ----

    function _expectInvalid(bytes32 leaf, bytes32[] memory proof) private {
        assertFalse(tree.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH24.InvalidProof.selector);
        tree.claim(5, leaf, proof);
        assertFalse(tree.isClaimed(5));
    }

    function _slotsWrittenByClaim(uint256 index) private returns (bytes32[] memory writes) {
        vm.record();
        tree.claim(index, leafAt(0), proofAt(0));
        (, writes) = vm.accesses(address(tree));
    }

    function _shared(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 count) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) ++count;
            }
        }
    }
}
