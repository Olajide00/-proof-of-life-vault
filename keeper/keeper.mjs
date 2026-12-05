#!/usr/bin/env node
/**
 * Proof-of-Life Keeper — "Set It and Forget It" automation
 * ========================================================
 * A tiny cron-friendly bot for the ProofOfLifeVault. Two jobs:
 *
 *  1. RECOVERY CRANK (default, always on)
 *     - Polls the vault status.
 *     - When the timeout is crossed (and not yet recovering) → startRecovery().
 *     - While recovery is running → executeRecovery(asset) for every asset
 *       whenever a new fraction unlocks (variant 1 ramps, variant 2 sweeps
 *       once after the grace window).
 *
 *  2. OPTIONAL AUTO-PROOF (AUTO_PROOF=1, demo/testing only)
 *     - Automatically answers the CURRENT challenge for the owner.
 *       Poke      → submitProof("")
 *       DustMemo  → submitProof(expectedMemo) with value == dustAmount
 *       Secret    → submitProof(SECRET_HEX)
 *     - ⚠ Enabling this defeats the dead-man's-switch purpose in production;
 *       it exists so you can demo the full loop (and challenge rotation)
 *       without hand-crafting proofs.
 *
 * Safety: this script needs NO special rights. Recovery actions are
 * permissionless on the vault and funds only ever move to the configured
 * recovery address. The private key only pays for gas.
 *
 * Usage:
 *   npm i && node keeper.mjs            # long-running loop
 *   node keeper.mjs --once             # single check (for cron/systemd timers)
 */

import { ethers } from "ethers";
import "dotenv/config";

// ---------------------------------------------------------------- config ---
const RPC_URL = process.env.RPC_URL || "https://sepolia.infura.io/v3/YOUR_KEY";
const VAULT_ADDRESS = process.env.VAULT_ADDRESS || "";
const PRIVATE_KEY = process.env.PRIVATE_KEY || "";
const POLL_SECONDS = Number(process.env.POLL_SECONDS || 30);
const DRY_RUN = (process.env.DRY_RUN || "1") !== "0"; // default: observe only
const AUTO_PROOF = (process.env.AUTO_PROOF || "0") === "1";
const SECRET_HEX = process.env.SECRET_HEX || "";      // 0x + 64 hex chars
// grace seconds after expiry before the keeper fires startRecovery
const FIRE_DELAY_SECONDS = Number(process.env.FIRE_DELAY_SECONDS || 5);

const ABI = [
  "function status() view returns (uint64 lastProof, uint64 timeout, bool expired, uint256 secondsRemaining, bool isRecovering, bool isFinished, uint8 challenge, uint256 epoch, uint8 mode, uint64 duration, address recoveryAddr, bool isPaused)",
  "function isExpired() view returns (bool)",
  "function currentChallenge() view returns (uint8)",
  "function challengeEpoch() view returns (uint256)",
  "function expectedMemo() view returns (bytes32)",
  "function dustAmount() view returns (uint256)",
  "function assetsList() view returns (address[])",
  "function assetState(address) view returns (uint256 accounted, uint256 swept, uint256 pending)",
  "function startRecovery() external",
  "function executeRecovery(address asset) external",
  "function submitProof(bytes proofData) external payable",
  "event RecoveryStarted(uint8 indexed mode, uint64 startedAt, address indexed triggeredBy)",
  "event RecoveryFundsReleased(address indexed asset, uint256 amount, uint256 fractionBps)",
  "event RecoveryCompleted(address indexed finishedBy)",
  "event ProofSubmitted(address indexed prover, uint8 indexed challengeType, uint256 indexed epoch)",
];

const CHALLENGE_NAMES = ["Poke", "DustMemo", "Secret"];
const MODE_NAMES = ["PhasedUnlock", "GraceFullTransfer"];

const log = (...a) => console.log(new Date().toISOString(), "|", ...a);
const fmtEth = (w) => ethers.formatEther(w);

async function main() {
  if (!VAULT_ADDRESS || !PRIVATE_KEY) {
    console.error("Set RPC_URL, VAULT_ADDRESS, PRIVATE_KEY in keeper/.env (see .env.example)");
    process.exit(1);
  }
  const provider = new ethers.JsonRpcProvider(RPC_URL);
  const signer = new ethers.Wallet(PRIVATE_KEY, provider);
  const vault = new ethers.Contract(VAULT_ADDRESS, ABI, signer);
  log(`keeper online | wallet ${signer.address} | vault ${VAULT_ADDRESS} | dryRun=${DRY_RUN} autoProof=${AUTO_PROOF}`);

  vault.on("RecoveryFundsReleased", (asset, amount, bps) =>
    log(`⚡ RecoveryFundsReleased asset=${asset} amount=${fmtEth(amount)} bps=${bps.toString()}`));
  vault.on("RecoveryCompleted", (by) => log(`✔ RecoveryCompleted by ${by} — vault terminal.`));

  await tick();
  if (process.argv.includes("--once")) return;
  setInterval(() => tick().catch((e) => log("tick error:", e.message || e)), POLL_SECONDS * 1000);
}

async function tick() {
  const s = await vaultStatus();
  log(
    `challenge=${CHALLENGE_NAMES[s.challenge]} epoch=${s.epoch} | ` +
    `${s.isFinished ? "FINISHED" : s.isRecovering ? "RECOVERING" : s.expired ? "EXPIRED" : `T-${fmtDuration(s.secondsRemaining)}`} | ` +
    `mode=${MODE_NAMES[s.mode]}${s.isPaused ? " | PAUSED" : ""}`
  );

  if (DRY_RUN) { log("dry-run: no transactions will be sent. Set DRY_RUN=0 to arm."); return; }

  // ---- 1. failure path -------------------------------------------------
  if (!s.isFinished && !s.isRecovering && s.expired && s.secondsRemaining === 0) {
    const deadline = Number(s.lastProof) + Number(s.timeout);
    const overdue = Math.floor(Date.now() / 1000) - deadline;
    if (overdue < FIRE_DELAY_SECONDS) { log(`expired ${overdue}s ago — waiting FIRE_DELAY_SECONDS=${FIRE_DELAY_SECONDS}s`); return; }
    log("🚨 timeout crossed → startRecovery()");
    try { const tx = await vault.startRecovery(); log("startRecovery tx:", tx.hash); await tx.wait(); return; }
    catch (e) { log("startRecovery failed (maybe a competitor beat us):", e.message?.split("\n")[0]); return; }
  }

  if (s.isRecovering) {
    const assets = await vault.assetsList();
    for (const asset of assets) {
      const [, , pending] = await vault.assetState(asset);
      if (pending > 0n) {
        log(`💰 releasing ${fmtEth(pending)} of ${asset === ethers.ZeroAddress ? "ETH" : asset} → recovery address`);
        try { const tx = await vault.executeRecovery(asset); log("executeRecovery tx:", tx.hash); await tx.wait(); }
        catch (e) { log(`executeRecovery(${asset}) failed:`, e.message?.split("\n")[0]); }
      }
    }
    return;
  }

  // ---- 2. optional auto-proof (demo) ------------------------------------
  if (AUTO_PROOF && !s.isFinished && !s.isPaused) {
    await autoProof(s);
  }
}

async function vaultStatus() {
  const r = await vault.status();
  return {
    lastProof: r[0], timeout: r[1], expired: r[2], secondsRemaining: r[3],
    isRecovering: r[4], isFinished: r[5], challenge: Number(r[6]), epoch: Number(r[7]),
    mode: Number(r[8]), duration: r[9], recoveryAddr: r[10], isPaused: r[11],
  };
}

async function autoProof(s) {
  try {
    if (s.challenge === 0) {
      log("🫀 auto-proof Poke → submitProof(\"\")");
      const tx = await vault.submitProof("0x"); log("tx:", tx.hash); await tx.wait();
    } else if (s.challenge === 1) {
      const dust = await vault.dustAmount();
      const memo = await vault.expectedMemo();
      log(`🫀 auto-proof DustMemo → submitProof(${memo}) value=${fmtEth(dust)} ETH`);
      const tx = await vault.submitProof(ethers.zeroPadValue(memo, 32), { value: dust });
      log("tx:", tx.hash); await tx.wait();
    } else if (s.challenge === 2) {
      if (!/^0x[0-9a-fA-F]{64}$/.test(SECRET_HEX)) { log("⚠ Secret challenge active but SECRET_HEX not set/valid"); return; }
      log("🫀 auto-proof Secret → submitProof(SECRET)");
      const tx = await vault.submitProof(SECRET_HEX); log("tx:", tx.hash); await tx.wait();
    }
  } catch (e) {
    log("autoProof failed:", e.message?.split("\n")[0]);
  }
}

function fmtDuration(sec) {
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600),
        m = Math.floor((sec % 3600) / 60), s = sec % 60;
  return `${d}d${String(h).padStart(2, "0")}h${String(m).padStart(2, "0")}m${String(s).padStart(2, "0")}s`;
}

main().catch((e) => { console.error(e); process.exit(1); });
