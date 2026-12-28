// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH24} from "../src/TimeLockMerkleDropH24.sol";
import {TreeVault} from "./helpers/TreeVault.sol";
import {DropHandler} from "./helpers/DropHandler.sol";

/// @notice Properties that hold after every sequence of claims, deposits, sweeps and time steps.
contract TimeLockMerkleDropH24InvariantTest is TreeVault {
    uint256 private constant OPEN = 1798736400;
    uint256 private constant CLOSE = 1798822800;

    TimeLockMerkleDropH24 private vault;
    DropHandler private handler;

    function setUp() public {
        (vault,) = installTreeVault(makeAddr("InvariantVault"));
        handler = new DropHandler(vault);
        bytes4[] memory actions = new bytes4[](5);
        actions[0] = handler.passTime.selector;
        actions[1] = handler.claim.selector;
        actions[2] = handler.deposit.selector;
        actions[3] = handler.forceEther.selector;
        actions[4] = handler.sweep.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// @notice Every wei sent in is in the vault or with a recipient the owner chose, and none left early.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 128
    function invariant_etherIsConservedAndLockedUntilExpiry() public view {
        _checkEther();
    }

    /// @notice Bit and record agree at every index, and a record never changes after the first claim.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 128
    function invariant_recordsMatchFirstClaimForever() public view {
        _checkRecords();
    }

    /// @notice The window follows the clock alone, and the supply, owner and deadlines never move.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 128
    function invariant_windowNeverReopensAndSupplyStaysZero() public {
        _checkWindow();
    }

    /// @notice Every call so far succeeded or reverted exactly as the brief orders it.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 128
    function invariant_everyOutcomeIsTheSpecifiedOne() public view {
        assertEq(handler.surprise(), "");
    }

    /// @dev Shows the handler can reach every outcome, so the invariants above are not vacuous.
    function test_handlerReachesEveryOutcome() public {
        handler.deposit(5 ether);
        handler.forceEther(3 ether);
        handler.claim(1, 0, 0, 0);
        handler.passTime(0); // OPEN - 1
        handler.claim(1, 0, 0, 0);
        handler.passTime(0); // OPEN
        assertEq(handler.time(), OPEN);
        handler.claim(1, 0, 0, 3);
        handler.claim(1, 0, 0, 4);
        handler.claim(1, 0, 0, 0);
        handler.claim(2, 0, 1, 0);
        handler.sweep(0, 0);
        handler.passTime(0); // CLOSE - 1
        handler.claim(2, 10, 7, 0);
        handler.sweep(0, 0);
        _checkAll();
        handler.passTime(0); // CLOSE
        assertEq(handler.time(), CLOSE);
        handler.claim(2, 1, 1, 0);
        handler.sweep(3, 0); // not the owner
        handler.sweep(0, 3); // refuses ETH
        handler.sweep(0, 4); // zero address
        handler.sweep(0, 5); // the vault itself
        assertEq(address(vault).balance, 8 ether);
        handler.sweep(0, 2); // sends half back
        assertEq(address(vault).balance, 4 ether);
        _checkAll();
        handler.sweep(0, 0);
        handler.sweep(0, 0); // nothing left
        assertEq(address(vault).balance, 0);
        assertEq(handler.sink().balance, 4 ether);
        _checkAll();

        assertEq(handler.claims(), 2);
        assertEq(handler.claimOutcomes(0), 2);
        assertEq(handler.claimOutcomes(TimeLockMerkleDropH24.NotYetUnlocked.selector), 2);
        assertEq(handler.claimOutcomes(TimeLockMerkleDropH24.InvalidProof.selector), 2);
        assertEq(handler.claimOutcomes(TimeLockMerkleDropH24.AlreadyClaimed.selector), 1);
        assertEq(handler.claimOutcomes(TimeLockMerkleDropH24.DropExpired.selector), 1);
        assertEq(handler.sweepOutcomes(0), 3);
        assertEq(handler.sweepOutcomes(TimeLockMerkleDropH24.SweepTooEarly.selector), 2);
        assertEq(handler.sweepOutcomes(TimeLockMerkleDropH24.NotOwner.selector), 1);
        assertEq(handler.sweepOutcomes(TimeLockMerkleDropH24.SweepFailed.selector), 1);
        assertEq(handler.sweepOutcomes(TimeLockMerkleDropH24.InvalidRecipient.selector), 2);
    }

    function _checkAll() private {
        _checkEther();
        _checkRecords();
        _checkWindow();
        assertEq(handler.surprise(), "");
    }

    function _checkEther() private view {
        uint256 held = address(vault).balance;
        assertEq(held, handler.modelBalance(), "vault balance differs from deposits less sweeps");
        assertEq(held + handler.sink().balance + handler.bouncer().balance, handler.totalIn(), "ETH lost or created");
        assertEq(handler.refuser().balance, 0, "a refusing recipient was paid");
        if (handler.time() < CLOSE) assertEq(held, handler.totalIn(), "ETH left before expiry");
    }

    function _checkRecords() private view {
        uint256 used;
        uint256 count = handler.indexCount();
        for (uint256 i; i < count; ++i) {
            (uint256 index, DropHandler.Expected memory expected) = handler.expectedAt(i);
            (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
            assertEq(vault.isClaimed(index), expected.claimed, "claimed bit");
            assertEq(claimant, expected.claimant, "claimant");
            assertEq(leaf, expected.leaf, "leaf");
            assertEq(claimedAt, expected.claimedAt, "timestamp");
            if (vault.isClaimed(index)) {
                ++used;
                assertTrue(claimedAt >= OPEN && claimedAt < CLOSE, "claimed outside the window");
                assertGe(handler.time(), claimedAt, "claimed in the future");
            }
        }
        assertEq(used, handler.claims(), "one bit per successful claim");
    }

    function _checkWindow() private {
        uint256 time = handler.time();
        vm.warp(time);
        assertEq(vault.isWindowOpen(), time >= 1798736400 && time < 1798822800, "window");
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertEq(vault.UNLOCK_AT(), OPEN);
        assertEq(vault.EXPIRES_AT(), CLOSE);
    }
}
