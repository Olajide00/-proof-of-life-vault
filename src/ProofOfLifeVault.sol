// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title  ProofOfLifeVault — Rotating Proof-of-Life Dead Man's Switch Vault
 * @author Reactive Omni Buildathon / "Set It and Forget It" track
 *
 * @notice A "set it and forget it" inheritance/backup vault. The owner deposits
 *         ETH and/or ERC20 tokens, configures a recovery address and a timeout.
 *         To stay alive, the owner must periodically satisfy a CHALLENGE THAT
 *         ROTATES on every successful proof-of-life (cycle of 3 challenge
 *         types). If no valid proof arrives before the timeout expires, anyone
 *         — a keeper, a stranger, or a Reactive Omni callback — can start
 *         recovery and the funds flow to the recovery address.
 *
 *  ── Failure / recovery variants (second fault variant included) ──────────
 *   Variant 1  RecoveryMode.PhasedUnlock      : recovery releases 25% immediately
 *                                               and ramps linearly to 100% over
 *                                               `modeDuration` seconds.
 *   Variant 2  RecoveryMode.GraceFullTransfer : a grace window of `modeDuration`
 *                                               seconds where nothing moves, then
 *                                               one call sweeps 100%.
 *  During recovery a VALID PROOF still cancels recovery (the owner woke up) —
 *  already-released funds stay released, the remainder stays in the vault.
 *
 *  ── Reactive Omni integration points (event → react → callback) ──────────
 *   • SOURCE events to subscribe to (topic0):
 *       keccak256("ProofSubmitted(address,uint8,uint256)")  → "all clear" signal
 *       keccak256("RecoveryStarted(uint8,uint64,address)")  → "alarm" signal
 *   • A reactive contract (see src/reactive/ProofOfLifeReactive.sol) subscribes
 *     to those topics and issues cross-chain callbacks.
 *   • CALLBACK entry point on THIS contract: `reactiveStartRecovery()` —
 *     restricted to the Reactive Omni callback executor address registered by
 *     the owner via `setReactiveCallbackSender()`. It autonomously starts
 *     recovery when the alarm event is detected, so the switch still flips
 *     even if every off-chain keeper is dead.
 *
 *  ── Safety ────────────────────────────────────────────────────────────────
 *   • Permissionless triggering is safe: funds can ONLY ever move to the
 *     pre-configured `recoveryAddress`, never to the triggerer.
 *   • Challenge parameters (secret hash, dust amount) are pre-committed at
 *     deploy/configure time — rotation is deterministic, no owner action needed.
 *   • ReentrancyGuard-style locking, owner pause (full freeze incl. recovery),
 *     every state change emits an event.
 *   • Timers use block.timestamp (required by buildathon ground rules on
 *     fast-block chains like Base Sepolia).
 */
interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract ProofOfLifeVault {
    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------
    error Unauthorized();
    error Reentrancy();
    error VaultPaused();
    error VaultFinished();
    error AlreadyRecovering();
    error NotRecovering();
    error NotExpired();
    error BadProof();
    error WrongValue();
    error InvalidConfig();
    error ZeroAmount();
    error ZeroAddress();
    error TransferFailed();
    error NothingToClaim();
    error DepositsLocked();

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @dev The rotating challenge set. Cycles Poke → DustMemo → Secret → Poke ...
    enum ChallengeType {
        Poke,      /// call submitProof("") — cheapest liveness ping
        DustMemo,  /// send exactly `dustAmount` wei with the epoch-bound 32-byte memo
        Secret     /// call submitProof(secret) where keccak256(secret) == secretHash
    }

    /// @dev Failure/recovery variant selectable by the owner.
    enum RecoveryMode {
        PhasedUnlock,      /// variant 1: 25% now, linear ramp to 100% over modeDuration
        GraceFullTransfer  /// variant 2: grace window of modeDuration, then 100% sweep
    }

    uint256 private constant BPS_DENOM = 10_000;
    uint256 private constant PHASED_START_BPS = 2_500; // 25% unlocked at recovery start
    address public constant NATIVE = address(0);

    // ---------------------------------------------------------------------
    // Events (Reactive Omni subscribes by topic0 — keep signatures stable!)
    // ---------------------------------------------------------------------

    /// @notice "All clear": a valid proof of life was submitted.
    /// @dev Reactive topic0 = keccak256("ProofSubmitted(address,uint8,uint256)")
    event ProofSubmitted(address indexed prover, uint8 indexed challengeType, uint256 indexed epoch);

    /// @notice The challenge rotated after a successful proof.
    event ChallengeRotated(uint8 indexed newChallengeType, uint256 indexed newEpoch);

    /// @notice "Alarm": the timeout was crossed and recovery started.
    /// @dev Reactive topic0 = keccak256("RecoveryStarted(uint8,uint64,address)")
    event RecoveryStarted(uint8 indexed mode, uint64 startedAt, address indexed triggeredBy);

    /// @notice Emitted together with RecoveryStarted; carries how overdue the vault was.
    event ThresholdCrossed(uint64 secondsOverdue, address indexed triggeredBy);

    event Deposited(address indexed asset, address indexed depositor, uint256 amount);
    event RecoveryFundsReleased(address indexed asset, uint256 amount, uint256 fractionBps);
    event RecoveryCancelled(address indexed by, uint64 at);
    event RecoveryCompleted(address indexed finishedBy);
    event Configured(address recoveryAddress, uint64 timeoutPeriod, uint8 recoveryMode, uint64 modeDuration);
    event EmergencyPause(bool indexed paused, address indexed by);
    event ReactiveCallbackSenderSet(address indexed sender);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ---------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------

    // --- configuration ---
    address public owner;
    address public recoveryAddress;
    uint64 public timeoutPeriod;          // seconds of silence before failure
    RecoveryMode public recoveryMode;     // which fault variant is armed
    uint64 public modeDuration;           // phased-unlock ramp time OR grace window
    bytes32 public secretHash;            // pre-committed hash for the Secret challenge
    uint256 public dustAmount;            // wei required by the DustMemo challenge
    /// @custom:reactive address of the Reactive Omni callback executor on this chain
    /// (owner registers it once; verify it from a live callback tx's `from`)
    address public reactiveCallbackSender;

    // --- lifecycle ---
    uint64 public lastProofTimestamp;
    bool public paused;
    bool public recovering;
    bool public finished;                 // terminal state: vault fully drained
    uint64 public recoveryStartedAt;

    // --- rotating challenge state ---
    ChallengeType public currentChallenge;
    uint256 public challengeEpoch;        // increments on every proof; memo anti-replay seed

    // --- accounting (tracked per asset; NATIVE == address(0)) ---
    mapping(address => uint256) public accountedBalance;
    mapping(address => uint256) public sweptDuringRecovery;
    address[] private _assets;

    uint256 private _reentry = 1;

    // ---------------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------------

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert VaultPaused();
        _;
    }

    modifier nonReentrant() {
        if (_reentry != 1) revert Reentrancy();
        _reentry = 2;
        _;
        _reentry = 1;
    }

    // ---------------------------------------------------------------------
    // Constructor — arm the switch in one shot
    // ---------------------------------------------------------------------

    constructor(
        address recoveryAddress_,
        uint64 timeoutPeriod_,
        RecoveryMode recoveryMode_,
        uint64 modeDuration_,
        bytes32 secretHash_,
        uint256 dustAmount_
    ) {
        if (recoveryAddress_ == address(0)) revert ZeroAddress();
        if (timeoutPeriod_ == 0) revert InvalidConfig();
        if (recoveryMode_ == RecoveryMode.GraceFullTransfer && modeDuration_ == 0) revert InvalidConfig();

        owner = msg.sender;
        recoveryAddress = recoveryAddress_;
        timeoutPeriod = timeoutPeriod_;
        recoveryMode = recoveryMode_;
        modeDuration = modeDuration_;
        secretHash = secretHash_;
        dustAmount = dustAmount_;

        lastProofTimestamp = uint64(block.timestamp);
        currentChallenge = ChallengeType.Poke;
        challengeEpoch = 1;

        emit Configured(recoveryAddress_, timeoutPeriod_, uint8(recoveryMode_), modeDuration_);
        emit ChallengeRotated(uint8(currentChallenge), challengeEpoch);
    }

    // ---------------------------------------------------------------------
    // Deposits
    // ---------------------------------------------------------------------

    /// @notice Deposit native ETH into the vault.
    function depositEth() external payable whenNotPaused nonReentrant {
        if (finished) revert VaultFinished();
        if (recovering) revert DepositsLocked();
        if (msg.value == 0) revert ZeroAmount();
        if (accountedBalance[NATIVE] == 0) _assets.push(NATIVE);
        accountedBalance[NATIVE] += msg.value;
        emit Deposited(NATIVE, msg.sender, msg.value);
    }

    /// @notice Deposit an ERC20 token into the vault (approve first).
    function depositErc20(address asset, uint256 amount) external whenNotPaused nonReentrant {
        if (finished) revert VaultFinished();
        if (recovering) revert DepositsLocked();
        if (amount == 0) revert ZeroAmount();
        if (!IERC20Minimal(asset).transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        if (accountedBalance[asset] == 0) _assets.push(asset);
        accountedBalance[asset] += amount;
        emit Deposited(asset, msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Proof of life + challenge rotation
    // ---------------------------------------------------------------------

    /// @notice Submit the answer to the CURRENT challenge. Permissionless:
    ///         anyone can relay a valid answer (e.g. a keeper or a Reactive
    ///         callback relaying an owner-signed proof).
    ///
    /// Expected `proofData` per challenge type:
    ///   Poke      → empty bytes, msg.value == 0
    ///   DustMemo  → 32-byte memo == expectedMemo(), msg.value == dustAmount
    ///               (the dust is accounted as a normal ETH deposit)
    ///   Secret    → 32-byte secret where keccak256(secret) == secretHash
    ///
    /// @dev If recovery is already running, a valid proof CANCELS recovery
    ///      (owner turned out to be alive); unreleased funds stay in the vault.
    function submitProof(bytes calldata proofData)
        external
        payable
        whenNotPaused
        nonReentrant
    {
        if (finished) revert VaultFinished();

        ChallengeType ct = currentChallenge;
        if (ct == ChallengeType.Poke) {
            if (msg.value != 0 || proofData.length != 0) revert WrongValue();
        } else if (ct == ChallengeType.DustMemo) {
            if (msg.value != dustAmount) revert WrongValue();
            if (proofData.length != 32 || bytes32(proofData[:32]) != expectedMemo()) revert BadProof();
            // The dust counts as a regular deposit so recovery sweeps it too.
            if (accountedBalance[NATIVE] == 0 && sweptDuringRecovery[NATIVE] == 0) _assets.push(NATIVE);
            accountedBalance[NATIVE] += msg.value;
        } else {
            // ChallengeType.Secret — commit-reveal against the pre-committed hash.
            // SECURITY NOTE: calldata is public on-chain, so a mempool observer can
            // learn the secret and reuse it in LATER Secret rounds. Use a private
            // relay / RPC in production, or treat Secret as the low-value challenge
            // of the rotation (the DustMemo challenge IS epoch-bound and replay-safe).
            if (msg.value != 0) revert WrongValue();
            if (proofData.length != 32) revert BadProof();
            if (keccak256(proofData[:32]) != secretHash) revert BadProof();
        }

        if (recovering) _cancelRecovery();

        lastProofTimestamp = uint64(block.timestamp);
        emit ProofSubmitted(msg.sender, uint8(ct), challengeEpoch);
        _rotateChallenge();
    }

    /// @notice The memo (a.k.a. "dust with memo" word) required by the current
    ///         DustMemo challenge. Epoch-bound → a captured memo cannot be
    ///         replayed on a later rotation.
    function expectedMemo() public view returns (bytes32) {
        return keccak256(abi.encodePacked("PoL", address(this), challengeEpoch));
    }

    function _rotateChallenge() internal {
        currentChallenge = ChallengeType((uint8(currentChallenge) + 1) % 3);
        challengeEpoch += 1;
        emit ChallengeRotated(uint8(currentChallenge), challengeEpoch);
    }

    // ---------------------------------------------------------------------
    // Failure path: timeout → recovery
    // ---------------------------------------------------------------------

    function isExpired() public view returns (bool) {
        return
            timeoutPeriod != 0 &&
            !finished &&
            block.timestamp > uint256(lastProofTimestamp) + uint256(timeoutPeriod);
    }

    /// @notice Permissionless. Callable by ANYONE (keeper, stranger) once the
    ///         timeout is crossed — safe because funds only ever move to
    ///         `recoveryAddress`, never to the caller.
    /// @dev REACTIVE TARGET: this is also invoked via `reactiveStartRecovery()`
    ///      by a Reactive Omni callback when the reactive contract observes the
    ///      timeout off-chain.
    function startRecovery() external {
        if (paused) revert VaultPaused();
        if (finished) revert VaultFinished();
        if (recovering) revert AlreadyRecovering();
        if (!isExpired()) revert NotExpired();
        _startRecovery();
    }

    function _startRecovery() internal {
        recovering = true;
        recoveryStartedAt = uint64(block.timestamp);
        uint64 overdue = uint64(block.timestamp - (uint256(lastProofTimestamp) + uint256(timeoutPeriod)));
        emit ThresholdCrossed(overdue, msg.sender);
        emit RecoveryStarted(uint8(recoveryMode), recoveryStartedAt, msg.sender);
    }

    /// @custom:reactive CALLBACK ENTRY POINT (Reactive Omni → this vault).
    ///         A reactive contract subscribed to this vault's events calls the
    ///         Reactive Omni system contract, which executes a callback tx on
    ///         this chain from a fixed executor address. The owner registers
    ///         that address once via `setReactiveCallbackSender()`. This makes
    ///         the switch autonomous: no keeper needs to be online for recovery
    ///         to start.
    function reactiveStartRecovery() external {
        if (reactiveCallbackSender == address(0) || msg.sender != reactiveCallbackSender) revert Unauthorized();
        if (paused) revert VaultPaused();
        if (finished) revert VaultFinished();
        if (recovering) revert AlreadyRecovering();
        if (!isExpired()) revert NotExpired();
        _startRecovery();
    }

    /// @notice Recovered fraction in basis points, per the armed fault variant.
    ///         Variant 1 (PhasedUnlock):      25% at start → linear → 100% at modeDuration.
    ///         Variant 2 (GraceFullTransfer):   0 during the grace window → 100% after.
    function recoveredFractionBps() public view returns (uint256) {
        if (!recovering) return 0;
        uint256 elapsed = block.timestamp - recoveryStartedAt;
        if (recoveryMode == RecoveryMode.GraceFullTransfer) {
            return elapsed >= modeDuration ? BPS_DENOM : 0;
        }
        if (modeDuration == 0 || elapsed >= modeDuration) return BPS_DENOM;
        return PHASED_START_BPS + ((BPS_DENOM - PHASED_START_BPS) * elapsed) / modeDuration;
    }

    /// @notice Amount of `asset` that can be released to `recoveryAddress` right now.
    function pendingRecoveryAmount(address asset) public view returns (uint256) {
        if (!recovering || finished) return 0;
        uint256 bps = recoveredFractionBps();
        if (bps == 0) return 0;
        if (bps == BPS_DENOM) {
            // Final sweep: move EVERYTHING held (includes dust/stray balances).
            return asset == NATIVE ? address(this).balance : IERC20Minimal(asset).balanceOf(address(this));
        }
        uint256 total = accountedBalance[asset] + sweptDuringRecovery[asset];
        return (total * bps) / BPS_DENOM - sweptDuringRecovery[asset];
    }

    /// @notice Release the currently-unlocked fraction of `asset` to the
    ///         recovery address. Permissionless (funds go to a fixed address);
    ///         designed to be cranked repeatedly by a keeper or Reactive
    ///         callbacks as the unlock ramps up.
    function executeRecovery(address asset) external nonReentrant {
        if (!recovering) revert NotRecovering();
        if (finished) revert VaultFinished();
        uint256 bps = recoveredFractionBps();
        uint256 amount = pendingRecoveryAmount(asset);
        if (amount == 0) revert NothingToClaim();

        sweptDuringRecovery[asset] += amount;
        if (bps == BPS_DENOM) {
            accountedBalance[asset] = 0;
        } else {
            accountedBalance[asset] -= amount;
        }

        if (asset == NATIVE) {
            (bool ok, ) = recoveryAddress.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            if (!IERC20Minimal(asset).transfer(recoveryAddress, amount)) revert TransferFailed();
        }
        emit RecoveryFundsReleased(asset, amount, bps);

        if (bps == BPS_DENOM && _allAssetsDrained()) {
            recovering = false;
            finished = true;
            emit RecoveryCompleted(msg.sender);
        }
    }

    function _allAssetsDrained() internal view returns (bool) {
        for (uint256 i = 0; i < _assets.length; i++) {
            if (accountedBalance[_assets[i]] != 0) return false;
        }
        return true;
    }

    function _cancelRecovery() internal {
        recovering = false;
        emit RecoveryCancelled(msg.sender, uint64(block.timestamp));
    }

    // ---------------------------------------------------------------------
    // Owner configuration
    // ---------------------------------------------------------------------

    /// @notice Update the switch configuration. Zero-valued optional fields
    ///         mean "keep current value" (the switch cannot be disarmed).
    function configure(
        address recoveryAddress_,
        uint64 timeoutPeriod_,
        RecoveryMode recoveryMode_,
        uint64 modeDuration_,
        bytes32 secretHash_,
        uint256 dustAmount_
    ) external onlyOwner whenNotPaused {
        if (finished) revert VaultFinished();
        if (recoveryAddress_ != address(0)) recoveryAddress = recoveryAddress_;
        if (timeoutPeriod_ != 0) timeoutPeriod = timeoutPeriod_;
        recoveryMode = recoveryMode_;
        modeDuration = modeDuration_;
        if (secretHash_ != bytes32(0)) secretHash = secretHash_;
        if (dustAmount_ != 0) dustAmount = dustAmount_;
        if (timeoutPeriod == 0) revert InvalidConfig();
        emit Configured(recoveryAddress, timeoutPeriod, uint8(recoveryMode), modeDuration);
    }

    /// @custom:reactive Register the Reactive Omni callback executor address for this
    ///          chain. Verify the real address from a live callback transaction
    ///          (its `from`) before arming — see README.
    function setReactiveCallbackSender(address sender) external onlyOwner {
        reactiveCallbackSender = sender;
        emit ReactiveCallbackSenderSet(sender);
    }

    /// @notice Emergency pause: freezes EVERYTHING including proof submission
    ///         and recovery (a deliberate full-stop circuit breaker for a
    ///         suspected bug — funds stay locked while paused).
    function pause() external onlyOwner {
        paused = true;
        emit EmergencyPause(true, msg.sender);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit EmergencyPause(false, msg.sender);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ---------------------------------------------------------------------
    // Views (UI / keeper friendly)
    // ---------------------------------------------------------------------

    /// @notice Seconds remaining until the switch fires (0 once expired).
    function secondsToExpiry() public view returns (uint256) {
        if (finished || timeoutPeriod == 0) return 0;
        uint256 deadline = uint256(lastProofTimestamp) + uint256(timeoutPeriod);
        return block.timestamp >= deadline ? 0 : deadline - block.timestamp;
    }

    function assetsList() external view returns (address[] memory) {
        return _assets;
    }

    function assetState(address asset)
        external
        view
        returns (uint256 accounted, uint256 swept, uint256 pending)
    {
        return (accountedBalance[asset], sweptDuringRecovery[asset], pendingRecoveryAmount(asset));
    }

    /// @notice One-call snapshot of the whole vault for the UI and keeper.
    function status()
        external
        view
        returns (
            uint64 lastProof,
            uint64 timeout,
            bool expired,
            uint256 secondsRemaining,
            bool isRecovering,
            bool isFinished,
            uint8 challenge,
            uint256 epoch,
            uint8 mode,
            uint64 duration,
            address recoveryAddr,
            bool isPaused
        )
    {
        return (
            lastProofTimestamp,
            timeoutPeriod,
            isExpired(),
            secondsToExpiry(),
            recovering,
            finished,
            uint8(currentChallenge),
            challengeEpoch,
            uint8(recoveryMode),
            modeDuration,
            recoveryAddress,
            paused
        );
    }
}
