# TimeLockMerkleDropH24

**Hour 24 — Full Circle (360°) · The Mirror Box Unmasks on the Other Side**

The final cee.wtf Secret Santa (#simsanta) drop records the first successful caller for each index during a fixed 24-hour window. Claims are free apart from gas. They mint nothing and pay no ETH. There is no protocol token, fee, pause switch, proxy, upgrade path or ownership transfer.

> **Any holder of a valid (leaf, proof) pair can record any unused index while the window is open.** `claim` requires a nonempty proof that passes the specified [OpenZeppelin verifier](https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v5.4.0/contracts/utils/cryptography/MerkleProof.sol#L42-L59), so the public root with no siblings is rejected with `InvalidProof` (a tree whose only leaf is the root therefore cannot be claimed). `verifyLeaf` itself stays exactly `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` and still returns true for `(MERKLE_ROOT, [])`. The contract never derives a leaf from the caller or index, and used leaves are not marked: a published proof can be copied, reused at other indices, submitted ahead of someone else, and an internal node of the tree verifies with its shorter path. A record shows who submitted first. Never use it alone to authorize a reward or establish identity. Binding leaves to index and caller would need the organizer's leaf encoding, which the brief does not give.

## Sepolia deployment

| Parameter | Fixed value |
| --- | --- |
| Chain | Sepolia, 11155111 |
| Single application | [`src/TimeLockMerkleDropH24.sol:TimeLockMerkleDropH24`](src/TimeLockMerkleDropH24.sol) |
| Constructor | Zero arguments, zero ETH |
| `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |
| `symbol()` / `totalSupply()` | `TLMD24` / `0` |
| `DROP_HOUR` | `24` |
| `UNLOCK_AT` inclusive | `1798736400` · 2026-12-31 17:00:00 UTC |
| `EXPIRES_AT` exclusive | `1798822800` · 2027-01-01 17:00:00 UTC |
| `MERKLE_ROOT` | `0xacfc730ed38a49899b4c65f3738ba955af3ca5774fa7c82504f51638c90220dc` |

IdentityMD handles the manifest, independent review and deployment. The owner is fixed in the bytecode so the factory receives no authority. The constructor initializes the reentrancy guard without consulting time or external contracts. Deploy before unlock to allow the entire 86,400-second window. A late deployment succeeds and never extends the deadline.

## After launch

1. The launch operator verifies the deployed source and the values above, then publishes the confirmed Sepolia address. There are no setters, initialization calls or funding requirements.
2. The organizer supplies the intended indices, raw 32-byte leaves and sibling hashes in leaf-to-root order. Clients can check `verifyLeaf(leaf, proof)` at any time using OpenZeppelin's sorted-pair Keccak convention. Check `isWindowOpen()` and `isClaimed(index)` separately. The inclusion block's timestamp and transaction order decide the outcome.
3. Call `claim(index, leaf, proof)` with zero value. Errors take precedence in the order `NotYetUnlocked`, `DropExpired`, `AlreadyClaimed`, `InvalidProof`. Success sets one bit per index in a 256-bit word and emits `DropClaimed` with indexed hour, index and caller. Read `claimRecord(index)` for the caller, leaf and uint64 timestamp. Unused records return all zeros. Records persist after expiry.
4. The owner safeguards access to the fixed account. Anyone can send optional native ETH with empty calldata. From the expiry timestamp onward, only the owner can call `sweepAfterExpiry(to)` to send the full balance to a payable recipient. The zero address and the vault itself are rejected. An empty sweep succeeds without a transfer. A successful transfer emits `Swept(to, amount)`. A failed transfer reverts and the owner can retry with another recipient. Later deposits can be swept again. Loss of owner access strands ETH. There is no token recovery function.

## Local checks

Foundry pins Solidity 0.8.24, the Shanghai EVM target, 200 optimizer runs and `bytecode_hash = "none"`. With Foundry and that compiler installed, checks need no network, RPC, wallet or dependency installation.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x368c68c8e685df28c7f5466c1763ac2a5c8f1844501cf435bd7bb82a7c1ca8ee forge test --fuzz-runs 10000
forge fmt --check
```

[The tests](test/TimeLockMerkleDropH24.t.sol) cover deployment across timestamps, exact window boundaries, event data, error precedence, bitmap isolation, payment rejection, ETH conservation, failed transfers and an authorized reentrant callback. The brief supplies a root without a tree, so successful claims run against [a harness](test/helpers/TreeVault.sol) that installs the vault's own runtime bytecode with the root constant replaced by the root of an 8-leaf sorted-pair test tree, giving real three-sibling proofs. Against the actual root the tests check that an empty proof is always rejected, including the root itself as the leaf. Wrong siblings, wrong leaves and another leaf's proof exercise rejection. The organizer should check the intended proofs before publication.

For review of Forge lint warnings, the time checks intentionally use block timestamps. The expiry check bounds the value before conversion to uint64. Claim verification and bitmap updates use internal library functions, so the claim path never hands control to another contract. The only external call sends ETH inside the [reentrancy guard](lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol).

Vendored source includes the required parts of [OpenZeppelin Contracts 5.4.0](lib/openzeppelin-contracts/contracts) under its [MIT license](lib/openzeppelin-contracts/LICENSE) and [forge-std 1.9.7](lib/forge-std/src) for tests under [MIT](lib/forge-std/LICENSE-MIT) or [Apache-2.0](lib/forge-std/LICENSE-APACHE). The application requires no library deployments.
