// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title  RecoveryCallbackReceiver — destination-chain landing pad for Reactive Omni callbacks
 * @notice Deployed on the DESTINATION chain (any EVM chain Reactive Omni can
 *         deliver callbacks to). This is where the cross-chain consequences of
 *         the origin vault's alarm / all-clear signals land.
 *
 *  Real work performed on this chain:
 *   • onRecoveryStarted  → records the alarm; if a MIRROR vault is wired on
 *                          this chain (same ProofOfLifeVault code holding
 *                          assets here), it starts recovery on it too —
 *                          cross-chain dead-man's-switch propagation.
 *   • onLifeConfirmed    → records the latest proof-of-life seen on the origin
 *                          chain; downstream contracts can rely on it.
 *
 *  SECURITY: callbacks arrive from the Reactive Omni callback executor. Set
 *  `callbackSender` to the exact executor address used on your destination
 *  chain — verify it from a live callback transaction's `from` field (see
 *  README § Reactive Omni wiring). Deploy with sender = address(0) first,
 *  observe one callback, then owner-set the sender.
 */
interface IOriginVault {
    function startRecovery() external;
}

contract RecoveryCallbackReceiver {
    error Unauthorized();

    struct RecoveryInfo {
        uint8 mode;                 // RecoveryMode of the origin vault
        uint64 startedAtOnOrigin;   // when recovery started on the origin chain
        address originVault;        // origin vault address
        uint256 originChainId;      // origin chain id
        uint64 receivedAt;          // when the callback landed here
    }

    /// @dev Reactive Omni callback executor on THIS chain. Kept owner-settable
    ///      (not hardcoded) because it is chain-specific — verify from a live
    ///      callback tx before arming.
    address public callbackSender;
    address public owner;

    /// @notice Optional mirror ProofOfLifeVault on this chain that should also
    ///         start recovery when the origin vault's alarm lands.
    address public mirrorVault;

    RecoveryInfo public lastRecovery;
    uint64 public lastLifeConfirmedAt;
    bool public everTriggered;

    event RecoveryTriggeredRemotely(
        uint8 mode, uint64 startedAtOnOrigin, address indexed originVault, uint256 indexed originChainId, uint64 receivedAt
    );
    event LifeConfirmedRemotely(
        address indexed originVault, uint256 indexed originChainId, address indexed prover, uint8 challengeType, uint256 epoch, uint64 receivedAt
    );
    event MirrorVaultRecoveryAttempted(address indexed mirrorVault, bool success);
    event CallbackSenderSet(address indexed sender, address indexed by);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    /// @param callbackSender_ Reactive Omni callback executor on this chain,
    ///        or address(0) while still observing live callbacks.
    /// @param mirrorVault_    optional local vault to crank on alarm (address(0) = none).
    constructor(address callbackSender_, address mirrorVault_) {
        owner = msg.sender;
        callbackSender = callbackSender_;
        mirrorVault = mirrorVault_;
    }

    modifier onlyCallbackSender() {
        if (callbackSender == address(0) || msg.sender != callbackSender) revert Unauthorized();
        _;
    }

    /// @notice Alarm callback delivered by Reactive Omni (see ProofOfLifeReactive).
    function onRecoveryStarted(uint8 mode, uint64 startedAtOnOrigin, address originVault, uint256 originChainId, address triggeredBy)
        external
        onlyCallbackSender
    {
        lastRecovery = RecoveryInfo({
            mode: mode,
            startedAtOnOrigin: startedAtOnOrigin,
            originVault: originVault,
            originChainId: originChainId,
            receivedAt: uint64(block.timestamp)
        });
        everTriggered = true;
        emit RecoveryTriggeredRemotely(mode, startedAtOnOrigin, originVault, originChainId, uint64(block.timestamp));

        // Real cross-chain work: propagate the alarm into a local mirror vault.
        if (mirrorVault != address(0)) {
            try IOriginVault(mirrorVault).startRecovery() {
                emit MirrorVaultRecoveryAttempted(mirrorVault, true);
            } catch {
                emit MirrorVaultRecoveryAttempted(mirrorVault, false);
            }
        }
        // `triggeredBy` is part of the documented callback payload for audit trails.
        (triggeredBy);
    }

    /// @notice All-clear callback delivered by Reactive Omni when the origin
    ///         vault receives a valid proof of life.
    function onLifeConfirmed(address originVault, uint256 originChainId, address prover, uint8 challengeType, uint256 epoch)
        external
        onlyCallbackSender
    {
        lastLifeConfirmedAt = uint64(block.timestamp);
        emit LifeConfirmedRemotely(originVault, originChainId, prover, challengeType, epoch, lastLifeConfirmedAt);
    }

    function setCallbackSender(address sender) external onlyOwner {
        callbackSender = sender;
        emit CallbackSenderSet(sender, msg.sender);
    }

    function setMirrorVault(address mirrorVault_) external onlyOwner {
        mirrorVault = mirrorVault_;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        address prev = owner;
        owner = newOwner;
        emit OwnershipTransferred(prev, newOwner);
    }
}
