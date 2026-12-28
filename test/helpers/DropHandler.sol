// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreeVault} from "./TreeVault.sol";
import {TimeLockMerkleDropH24} from "../../src/TimeLockMerkleDropH24.sol";

/// @dev Sends half of whatever it is paid straight back to the payer.
contract Bouncer {
    receive() external payable {
        (bool ok,) = msg.sender.call{value: msg.value / 2}("");
        require(ok, "bounce failed");
    }
}

/// @dev Has no way to accept ETH.
contract Refuser {}

/// @notice Drives one vault with bounded random calls and keeps an independent model of it.
/// @dev The model is written from the brief with literal times, never read back from the vault. An
/// outcome the model does not predict is recorded in `surprise` instead of asserted here, because a
/// revert inside a handler is discarded by forge's default invariant settings.
contract DropHandler is TreeVault {
    uint256 internal constant OPEN = 1798736400;
    uint256 internal constant CLOSE = 1798822800;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct Expected {
        bool claimed;
        address claimant;
        bytes32 leaf;
        uint256 claimedAt;
    }

    TimeLockMerkleDropH24 public immutable vault;
    address payable public immutable sink;
    address payable public immutable bouncer;
    address payable public immutable refuser;

    uint256[] internal indices;
    address[] internal callers;
    mapping(uint256 index => Expected) internal model;

    uint256 public time = OPEN - 2 hours;
    uint256 public modelBalance;
    uint256 public totalIn;
    uint256 public claims;
    string public surprise;
    mapping(bytes4 outcome => uint256) public claimOutcomes;
    mapping(bytes4 outcome => uint256) public sweepOutcomes;

    constructor(TimeLockMerkleDropH24 vault_) {
        vault = vault_;
        sink = payable(makeAddr("sink"));
        bouncer = payable(address(new Bouncer()));
        refuser = payable(address(new Refuser()));
        // Both sides of each bitmap word boundary, and both ends of the index range.
        indices = [
            uint256(0),
            1,
            255,
            256,
            257,
            511,
            512,
            1 << 128,
            type(uint256).max - 256,
            type(uint256).max - 255,
            type(uint256).max
        ];
        callers = [OWNER, makeAddr("claimant one"), makeAddr("claimant two"), address(this), address(vault_)];
    }

    // ---- actions ----

    /// @dev One call in four lands exactly on the next boundary; the others move by up to three hours.
    function passTime(uint256 seed) external {
        if (seed % 4 == 0) {
            if (time < OPEN - 1) time = OPEN - 1;
            else if (time < OPEN) time = OPEN;
            else if (time < CLOSE - 1) time = CLOSE - 1;
            else if (time < CLOSE) time = CLOSE;
            else time += 365 days;
        } else {
            time += (seed >> 2) % 3 hours;
        }
    }

    /// @param kind 0 to 2 send a genuine proof, 3 a wrong leaf, 4 the bare root with no proof.
    function claim(uint256 callerSeed, uint256 indexSeed, uint256 leafSeed, uint256 kind) external {
        address caller = callers[callerSeed % callers.length];
        uint256 index = indices[indexSeed % indices.length];
        bytes32 leaf = leafAt(leafSeed % LEAVES);
        bytes32[] memory proof = proofAt(leafSeed % LEAVES);
        kind %= 5;
        if (kind == 3) leaf = ~leaf;
        if (kind == 4) (leaf, proof) = (buildRoot(), new bytes32[](0));

        bytes4 expected;
        if (time < OPEN) expected = TimeLockMerkleDropH24.NotYetUnlocked.selector;
        else if (time >= CLOSE) expected = TimeLockMerkleDropH24.DropExpired.selector;
        else if (model[index].claimed) expected = TimeLockMerkleDropH24.AlreadyClaimed.selector;
        else if (kind > 2) expected = TimeLockMerkleDropH24.InvalidProof.selector;

        bytes4 actual = _send(caller, abi.encodeCall(vault.claim, (index, leaf, proof)));
        ++claimOutcomes[actual];
        if (actual != expected) surprise = "claim did not end as the brief says";
        if (expected == bytes4(0)) {
            model[index] = Expected(true, caller, leaf, time);
            ++claims;
        }
    }

    function deposit(uint96 amount) external {
        vm.warp(time);
        vm.deal(address(this), amount);
        (bool ok,) = address(vault).call{value: amount}("");
        if (!ok) {
            surprise = "a plain deposit was refused";
            return;
        }
        modelBalance += amount;
        totalIn += amount;
    }

    /// @dev ETH can arrive without a call: a block reward or a SELFDESTRUCT beneficiary.
    function forceEther(uint96 amount) external {
        vm.deal(address(vault), address(vault).balance + amount);
        modelBalance += amount;
        totalIn += amount;
    }

    function sweep(uint256 callerSeed, uint256 recipientSeed) external {
        // Half of the attempts come from the owner.
        address caller = callerSeed % 2 == 0 ? OWNER : callers[(callerSeed >> 1) % callers.length];
        address payable[6] memory recipients =
            [sink, sink, bouncer, refuser, payable(address(0)), payable(address(vault))];
        address payable to = recipients[recipientSeed % recipients.length];

        bytes4 expected;
        if (caller != OWNER) expected = TimeLockMerkleDropH24.NotOwner.selector;
        else if (time < CLOSE) expected = TimeLockMerkleDropH24.SweepTooEarly.selector;
        else if (to == address(0) || to == address(vault)) expected = TimeLockMerkleDropH24.InvalidRecipient.selector;
        else if (to == refuser && modelBalance != 0) expected = TimeLockMerkleDropH24.SweepFailed.selector;

        bytes4 actual = _send(caller, abi.encodeCall(vault.sweepAfterExpiry, (to)));
        ++sweepOutcomes[actual];
        if (actual != expected) surprise = "sweep did not end as the brief says";
        if (expected == bytes4(0)) modelBalance = to == bouncer ? modelBalance / 2 : 0;
    }

    // ---- views for the invariants ----

    function indexCount() external view returns (uint256) {
        return indices.length;
    }

    function expectedAt(uint256 i) external view returns (uint256 index, Expected memory expected) {
        index = indices[i];
        expected = model[index];
    }

    /// @dev Zero for success, the custom error's selector for a revert.
    function _send(address caller, bytes memory data) private returns (bytes4) {
        vm.warp(time);
        vm.prank(caller);
        (bool ok, bytes memory returned) = address(vault).call(data);
        if (ok) return bytes4(0);
        return returned.length < 4 ? bytes4(0xffffffff) : bytes4(returned);
    }
}
