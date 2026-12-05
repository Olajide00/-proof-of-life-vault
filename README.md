Proof-of-Life Vault
A dead man's switch for your crypto. Arm it once. Prove you're alive with a challenge thatchanges every time. If you ever go silent, the vault recovers itself — across chains — and yourfunds reach the person you chose.

SolidityFoundryReactive OmniLicenseUI

How it works ·Run it yourself ·Business model ·Security

The problem
If you hold crypto and something happens to you — accident, kidnapping, just losing your keys —your funds are gone forever. Most "solutions" are either a trusted friend (they can steal), acustodian (they can fail), or a static timer you must remember to reset by hand forever.

What I built
A self-contained inheritance system: a vault contract, a cross-chain automation layer, a keeperbot, and a one-file web app.

Rotating proof-of-life. Staying "alive" isn't clicking the same button forever. Everysuccessful proof rotates the challenge to the next one in a cycle of three:
Challenge	What you do	Anti-abuse
Poke	one free call	—
DustMemo	send the exact dust amount with a 32-byte memo	memo is epoch-bound — captured memos can't be replayed
Secret	reveal a pre-image committed at setup	keccak256(secret) was stored before you could be coerced
Two recovery variants (choose at deploy):
Variant 1 — PhasedUnlock	Variant 2 — GraceFullTransfer
After timeout	25% released immediately, then a linear ramp to 100% over the configured period	nothing moves during a grace window, then one call sweeps 100%
Good for	spreading out a large estate	simple, fast settlement
It saves itself. The vault's alarm event (RecoveryStarted) and all-clear event(ProofSubmitted) are watched by a Reactive Omni contract that delivers cross-chaincallbacks — an alarm propagates to a mirror vault on another chain, so the switch stillflips even if every server of mine is offline.
False-alarm friendly. If the owner resurfaces mid-recovery, one valid proof cancels it(RecoveryCancelled) and re-arms the switch. Funds already released stay released; the rest stays.
Permissionless by design, safe by construction. Anyone can trigger recovery — a keeper, astranger, a callback. It doesn't matter, because funds can only ever move to thepre-configured recovery address. There is nothing to grief and nothing to steal.
How it works
     ORIGIN CHAIN (e.g. Sepolia)              REACTIVE OMNI CHAIN                 DESTINATION CHAIN (e.g. Base Sepolia)┌────────────────────────────┐      ┌──────────────────────────┐      ┌─────────────────────────────────┐│ ProofOfLifeVault           │      │ ProofOfLifeReactive      │      │ RecoveryCallbackReceiver        ││                            │ log  │                          │ cb   │                                 ││ deposits (ETH / ERC20)     │──────▶  subscribed topic0:     │──────▶  onRecoveryStarted()             ││ rotating challenges        │      │  · RecoveryStarted (alarm)│      │   → records alarm               ││ submitProof() → rotation   │      │  · ProofSubmitted (clear) │      │   → cranks the mirror vault     ││ timeout → startRecovery()  │      │                          │      │  onLifeConfirmed()              ││ reactiveStartRecovery() ◀──┼──────┤  react(LogRecord)        │      │   → records latest proof-of-life││    (callback entry point)  │      │  → requestCallbackV_1_0()│      │                                 │└────────────────────────────┘      └──────────────────────────┘      └─────────────────────────────────┘      also watched by: keeper/keeper.mjs (recovery crank + optional demo auto-proof)      human interface: ui/index.html (single-file dApp — no build step)
Happy path: deploy → deposit → prove life on schedule (the UI shows the countdown, computesthe memo for you, and tells you exactly what the current challenge wants). Each proof resets thetimer and rotates the challenge.

Failure path: silence past timeoutPeriod → isExpired() → anyone fires startRecovery()(keeper / stranger / Reactive callback) → the armed variant releases funds in slices →executeRecovery(asset) cranks each release to the recovery address → vault closes when drained.

Run it yourself
Everything is self-hostable and free — no fee, no account, no permission.

git clone https://github.com/Olajide00/proof-of-life-vault.gitcd proof-of-life-vault# 1 — deploy the vault (origin chain, e.g. Sepolia)export PRIVATE_KEY=0x... RECOVERY_ADDRESS=0xHeir TIMEOUT_SECONDS=86400export RECOVERY_MODE=1 MODE_DURATION=259200    # variant 2, 3-day grace windowexport SECRET="a memorable secret" DUST_AMOUNT_ETH=0.0001forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify# 2 — deploy the reactive watcher (Reactive Omni chain) — see README history / §Reactive belowforge script script/DeployReactive.s.sol --rpc-url $REACTIVE_OMNI_RPC --broadcast# 3 — deploy the callback receiver (destination chain)forge script script/DeployReceiver.s.sol --rpc-url $DEST_RPC --broadcast
Then open ui/index.html in a browser (ethers loads from CDN, no build step), connect MetaMask,paste your vault address, and manage everything from there: deposits, configuration, one-clickproofs, live countdown, recovery.

To run the keeper bot:

cd keeper && cp .env.example .env   # fill in RPC_URL, VAULT_ADDRESS, PRIVATE_KEYnpm i && node keeper.mjs            # DRY_RUN=1 by default: it only observes and logs
Cross-chain wiring (reactive contracts + callback sender verification) is documented insrc/reactive/ — start with ProofOfLifeReactive.sol.

Demo & deployed instances
Item	Value
Demo video	YOUR_VIDEO_URL_HERE
Vault (Sepolia)	0x_YOUR_VAULT_ADDRESS
Reactive watcher (Reactive Omni)	0x_YOUR_REACTIVE_ADDRESS
Callback receiver (Base Sepolia)	0x_YOUR_RECEIVER_ADDRESS
Example recovery tx	0x_YOUR_TX_HASH
Screenshots
Live countdown & challenge	Recovery in progress
Vault UI screenshot	Recovery screenshot
(drop two screenshots of the running UI into a docs/ folder with those names — 30 seconds with Win+Shift+S)

Business model
The repo is free and open (MIT). Two ways it monetizes:

Fee-on-recovery (built in). Deploy the vault with FEE_TREASURY + FEE_BPS (capped at2% on-chain) and a small share of every recovery release is routed to the treasury — immutable,transparent, paid only when the product delivers. Self-hosted deployments set the fee to zero.
export FEE_TREASURY=0xYourTreasury FEE_BPS=50     # 0.5%forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast# then hand ownership to the customer: vault.transferOwnership(customer)
The fee is baked in at deploy time, so a provider can sell "managed vault deployments" whilethe customer keeps full control of their own recovery address, timeout, and challenges.
Keeper-as-a-service. The keeper bot is the hard part of every dead man's switch (whowatches, 24/7, reliably?). Offer managed watching + recovery cranking as a subscription.
Security status
Reentrancy-guarded, owner pause as a full-freeze circuit breaker, timestamp-based timers(robust on fast-block chains), every state change emits an event, permissionless functions aresafe because funds only move to the configured recovery address.
Honest disclosure: this code is unaudited and deployed on testnets so far. Do not put realsavings in it before an independent audit. Known MVP trade-offs (plaintext secret visibility incalldata, unbounded asset list, direct token transfers bypassing accounting) are documented inthe contract comments and src/ProofOfLifeVault.sol Security section.
Roadmap
 Testnet demo end-to-end (origin event → reactive → cross-chain callback)
 Independent security review
 Gasless proof relay (owner signs, relayer submits)
 Mobile-friendly UI + PWA
 More destination chains for callbacks
License
MIT — see LICENSE. Managed deployments and commercial support available:adejobiolajide00@gmail.com (open an issue or reach me at the handle below).

Built by @Olajide00 — feedback and PRs welcome.
