# Proof-of-Life Vault — a Rotating Dead Man's Switch for Reactive Omni

**Track: "Set It and Forget It" — Reactive Omni Buildathon (Reactive Network × DoraHacks)**

A vault you configure **once** and never touch again — unless you're alive. The owner deposits
ETH/ERC20 tokens and periodically proves life by satisfying a challenge that **rotates on every
proof** (`Poke → DustMemo → Secret → Poke …`). When the owner goes silent past the timeout, the
switch flips **by itself**: keepers, strangers, and — most importantly — **Reactive Omni
callbacks** can all trigger recovery, and funds flow exclusively to the pre-committed recovery
address.

> Why this fits "Set It and Forget It" (the track brief: *a tool you'd actually keep running ·
> a clear personal purpose · a creative take on event-driven logic*):
> - **Actually keep running:** the reactive contract watches the vault 24/7 on-chain; no one has
>   to be online for the switch to work.
> - **Clear personal purpose:** inheritance / emergency backup for your crypto — the canonical
>   "what if I disappear" problem.
> - **Creative event-driven logic:** proof-of-life isn't a static button press; it's a rotating
>   challenge. The vault emits *alarm* (`RecoveryStarted`) and *all-clear* (`ProofSubmitted`)
>   events that a reactive contract turns into cross-chain actions — in **both directions**.

---

## 1. Architecture

```
        ORIGIN CHAIN (e.g. Sepolia)                REACTIVE OMNI CHAIN                 DESTINATION CHAIN (e.g. Base Sepolia)
┌─────────────────────────────────┐      ┌─────────────────────────────┐      ┌────────────────────────────────────┐
│  ProofOfLifeVault               │      │  ProofOfLifeReactive        │      │  RecoveryCallbackReceiver          │
│                                 │      │                             │      │                                    │
│  deposits (ETH/ERC20)           │ log  │  subscribed topic0:         │ cb   │  onRecoveryStarted()               │
│  rotating challenges            │──────▶  · RecoveryStarted (alarm) │──────▶   → records alarm                   │
│  submitProof() → rotation       │      │  · ProofSubmitted (clear)   │      │   → cranks mirrorVault             │
│  timeout → startRecovery()      │      │                             │      │  onLifeConfirmed()                 │
│  reactiveStartRecovery() ◀──────┼──────┤  react(LogRecord) decodes   │      │   → records latest proof-of-life   │
│      (callback entry point)     │      │  → requestCallbackV_1_0()   │      │                                    │
└─────────────────────────────────┘      └─────────────────────────────┘      └────────────────────────────────────┘
        also watched by: keeper/keeper.mjs (recovery crank + optional auto-proof)
        human interface: ui/index.html (single-file dApp)
```

- **Reactive Omni interfaces** are mirrored from the official docs (`src/reactive/ReactiveOmniBase.sol`):
  system contract `0x8888888888888888888888888888888888888888`, `subscribe(chainId, contract, topic0..3)`,
  `requestCallbackV_1_0(CallbackConfiguration_V_1_0)`, `react(LogRecord)` with `onlySystem`.
- Subscribed events (signatures are load-bearing — topic0 hashing):
  - `RecoveryStarted(uint8,uint64,address)` → **alarm**
  - `ProofSubmitted(address,uint8,uint256)` → **all-clear**

## 2. The two failure variants (fault-path design)

| | Variant 1 — `PhasedUnlock` | Variant 2 — `GraceFullTransfer` |
|---|---|---|
| Trigger | timeout crossed → `startRecovery()` (permissionless) | same |
| Behavior | **25% released immediately**, then linearly to **100%** over `modeDuration` | **grace window** (`modeDuration`) where nothing moves, then one call sweeps **100%** |
| Use case | long inheritance tail, adversary pressure spreads out | instant estate settlement, simpler for executors |
| Cancel | a valid proof cancels recovery at any time (released funds stay released) | same |

Both variants are one `RecoveryMode` enum on the same contract — deploy-time selectable,
owner-changeable via `configure()`.

## 3. User flow (happy path)

1. **Deploy** the vault with: recovery address, timeout, variant + duration, optional secret
   (only `keccak256(secret)` goes on-chain), dust amount.
2. **Deposit** ETH and/or ERC20 tokens (UI: Deposit card).
3. **Stay alive**, roughly once per interval, via the UI Proof card:
   - `Poke` → one click (`submitProof("")`).
   - `DustMemo` → one click: sends exactly `dustAmount` wei with the current 32-byte epoch-bound
     memo (`keccak256(abi.encodePacked("PoL", vault, epoch))`). Captured memos can't be replayed
     — the epoch changes every rotation, and the dust is accounted as a deposit.
   - `Secret` → paste the pre-image; the contract checks `keccak256(proof) == secretHash`
     (commit-reveal; calldata is public, so production users should relay privately —
     the DustMemo challenge is the epoch-bound, replay-safe one).
4. Each proof: resets `lastProofTimestamp`, **rotates** the challenge, bumps the epoch, emits
   `ProofSubmitted` + `ChallengeRotated` (the reactive contract relays "all clear" cross-chain).

**Failure (timeout) flow**

1. Silence past `lastProofTimestamp + timeoutPeriod` → `isExpired() == true`.
2. Recovery starts — any of: keeper bot (`keeper/keeper.mjs`), any stranger, or the **Reactive
   Omni callback** hitting `reactiveStartRecovery()` (gated to the registered callback executor).
   Emits `ThresholdCrossed` + `RecoveryStarted` → reactive contract fires the cross-chain alarm.
3. Funds unlock per the armed **variant** (25%→ramp, or grace→sweep) and `executeRecovery(asset)`
   moves each unlocked slice to `recoveryAddress` — permissionless crank, safe because the
   recipient is immutable-by-config and never the caller.
4. Plot twist: if the owner resurfaces during recovery, one valid proof **cancels** recovery
   (`RecoveryCancelled`) and re-arms the switch.

## 4. Repo layout

```
src/ProofOfLifeVault.sol             main contract (all Reactive integration points marked @reactive)
src/reactive/ReactiveOmniBase.sol    mirrored Reactive Omni interfaces (docs.reactive.network)
src/reactive/ProofOfLifeReactive.sol reactive contract: event → react → callback
src/reactive/RecoveryCallbackReceiver.sol  destination-chain landing pad (+ mirror-vault propagation)
script/Deploy.s.sol                  deploy #1 — vault on the origin chain
script/DeployReactive.s.sol          deploy #2 — reactive contract on the Reactive Omni chain
script/DeployReceiver.s.sol          deploy #3 — callback receiver on the destination chain
keeper/keeper.mjs                    off-chain keeper: recovery crank + optional auto-proof (demo)
ui/index.html                        single-file dApp (MetaMask, deposit/config/proof/recovery/events)
```

## 5. Deploy (Foundry)

```bash
# 1 — vault on the origin chain
export PRIVATE_KEY=0x... RECOVERY_ADDRESS=0xInheritor TIMEOUT_SECONDS=86400
export RECOVERY_MODE=1                 # 0=PhasedUnlock, 1=GraceFullTransfer
export MODE_DURATION=259200            # 3 days ramp / grace
export SECRET="my long neck of the woods"
export DUST_AMOUNT_ETH=0.0001
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify

# 2 — reactive contract on the Reactive Omni chain
export ORIGIN_CHAIN_ID=11155111 ORIGIN_VAULT=0xVault
export DESTINATION_CHAIN_ID=84532 DESTINATION_RECEIVER=0xReceiver
forge script script/DeployReactive.s.sol --rpc-url $REACTIVE_OMNI_RPC --broadcast
# then fund the reactive contract with REACT for callback execution costs

# 3 — receiver on the destination chain (unguarded first; see §6)
forge script script/DeployReceiver.s.sol --rpc-url $DEST_RPC --broadcast
```

Hardhat users: the three deployments are plain constructor calls — the same sequence works.

## 6. Reactive Omni wiring — verify the callback sender

Reactive Omni executes callback transactions from a dedicated executor address **per destination
chain**. Don't trust, verify:

1. Deploy `RecoveryCallbackReceiver` with `CALLBACK_SENDER=0x0` (unguarded observer mode).
2. Trigger one subscribed event (e.g. submit a proof on the origin vault).
3. Watch the destination chain for the callback tx (`onLifeConfirmed`); read its `from`.
4. Lock it in: `receiver.setCallbackSender(<from>)` and on the vault
   `vault.setReactiveCallbackSender(<executor for the ORIGIN chain>)` — the second one enables
   fully-autonomous `reactiveStartRecovery()` (no keeper required to flip the switch).

Demo evidence for judges = the full loop on-chain: origin event hash → reactive `react()` tx →
destination callback tx.

## 7. Keeper

```bash
cd keeper
cp .env.example .env       # fill RPC_URL, VAULT_ADDRESS, PRIVATE_KEY
npm i
node keeper.mjs            # DRY_RUN=1 default: observe & log only
DRY_RUN=0 node keeper.mjs  # armed: fires startRecovery + cranks executeRecovery
node keeper.mjs --once     # cron/systemd single-shot mode
```

- **Recovery crank (default):** starts recovery at timeout + `FIRE_DELAY_SECONDS`, releases each
  newly unlocked slice (works with both variants).
- **AUTO_PROOF=1 (demo only):** answers the current challenge automatically — use this to film
  the rotation (Poke → DustMemo → Secret) without hand-crafting proofs. Obviously this defeats
  the dead-man's-switch purpose in production; that's why it defaults off.
- The keeper wallet holds **no vault privileges** — it only pays gas; all actions are
  permissionless by design.

## 8. UI

Open `ui/index.html` in a browser (no build step — ethers v6 loads from CDN), connect MetaMask,
paste the vault address, Load. You get: live countdown + progress bar, state badges, the current
challenge with one-click proof actions (memo is computed for you), deposits, owner configuration,
recovery controls with per-asset releasable amounts, and a live event feed.

## 9. Security notes & honest MVP caveats

- Permissionless `startRecovery`/`executeRecovery` is safe: **funds only move to the configured
  recovery address**, never to the triggerer (no griefing possible pre-expiry, no profit possible post-expiry).
- Challenge params are pre-committed (secret hash, dust amount) → rotation is deterministic with
  zero owner action; a stolen memo or an old secret fails the current epoch.
- Owner `pause()` is a deliberate **full freeze** including recovery (bug circuit-breaker; funds
  lock while paused). Timers use `block.timestamp` per the buildathon ground rules for fast blocks.
- MVP caveats (documented, not hidden): recoveryAddress compromise is the classic DMS risk (use a
  cold wallet you can actually recover); `_assets` list is unbounded only by distinct deposits
  (keep the token set small); direct "donation" transfers of tokens bypass accounting — deposit
  via `depositErc20`; challenge answers are shareable, so a trusted relayer can submit for you
  (that's a feature for the Reactive path, a trust assumption for manual relay).

## 10. Submission checklist (deadline 5 Dec, 20:00 UTC)

- [ ] Public GitHub repo (this folder pushed as-is)
- [ ] Deployed addresses: vault (origin), reactive contract (Reactive Omni), receiver (destination)
- [ ] 3+ tx hashes showing the loop: origin event → react() → destination callback
- [ ] Demo video < 3 min: configure → proofs & rotation → let it expire → keeper/Reactive fires →
      funds released → (bonus) mirror vault on the destination chain starts recovery too
- [ ] DoraHacks project page with the above
