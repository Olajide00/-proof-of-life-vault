// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AbstractReactive, IReactive, ISystemContract, LogRecord, SYSTEM, REACTIVE_IGNORE} from "./ReactiveOmniBase.sol";

/**
 * @title  ProofOfLifeReactive — the reactive watcher for ProofOfLifeVault
 * @notice Deployed on the REACTIVE OMNI CHAIN (not on the vault's chain).
 *
 *  event → react → callback, end to end:
 *
 *   [Origin chain]  ProofOfLifeVault emits
 *                     ProofSubmitted(...)        → "all clear"
 *                     RecoveryStarted(...)       → "alarm"
 *        │
 *        ▼ (Reactive Omni observes the log; system contract calls react())
 *   [Reactive Omni chain]  ProofOfLifeReactive.react(LogRecord)
 *                            → decodes topics/data
 *                            → SYSTEM.requestCallbackV_1_0({...})
 *        │
 *        ▼ (Reactive Omni executes the callback tx on the destination chain)
 *   [Destination chain]  RecoveryCallbackReceiver.onRecoveryStarted / onLifeConfirmed
 *                            → records state, emits events, optionally cranks a
 *                              mirror vault on that chain (startRecovery()).
 *
 *  Both directions are handled: alarm (timeout) AND all-clear (proof) — so the
 *  destination chain always mirrors the true state of the origin vault.
 */
contract ProofOfLifeReactive is AbstractReactive {
    // topic0 of the vault events we watch (signatures MUST match the vault's events)
    uint256 public constant TOPIC_PROOF_SUBMITTED =
        uint256(keccak256("ProofSubmitted(address,uint8,uint256)"));
    uint256 public constant TOPIC_RECOVERY_STARTED =
        uint256(keccak256("RecoveryStarted(uint8,uint64,address)"));

    uint64 private constant CALLBACK_GAS_LIMIT = 1_000_000;

    uint256 public immutable originChainId;
    address public immutable originVault;
    uint256 public immutable destinationChainId;
    address public immutable destinationReceiver;

    /// @param originChainId_        chain where ProofOfLifeVault lives (e.g. 11155111 Sepolia)
    /// @param originVault_          address of the ProofOfLifeVault on that chain
    /// @param destinationChainId_   chain where RecoveryCallbackReceiver lives (e.g. 84532 Base Sepolia)
    /// @param destinationReceiver_  address of the RecoveryCallbackReceiver there
    /// @dev payable so the contract can be funded with REACT at deployment for
    ///      reactive execution costs.
    constructor(
        uint256 originChainId_,
        address originVault_,
        uint256 destinationChainId_,
        address destinationReceiver_
    ) payable {
        originChainId = originChainId_;
        originVault = originVault_;
        destinationChainId = destinationChainId_;
        destinationReceiver = destinationReceiver_;

        // Subscribe by topic0 only; topic1..3 wildcarded.
        SYSTEM.subscribe(originChainId_, originVault_, TOPIC_RECOVERY_STARTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, originVault_, TOPIC_PROOF_SUBMITTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @inheritdoc IReactive
    function react(LogRecord memory log_) external override onlySystem {
        if (log_.topic0 == TOPIC_RECOVERY_STARTED && log_.contractAddress == originVault) {
            // Event: RecoveryStarted(uint8 indexed mode, uint64 startedAt, address indexed triggeredBy)
            // topic1 = mode, topic2 = triggeredBy, data = abi.encode(startedAt)
            uint64 startedAt = abi.decode(log_.data, (uint64));
            _requestCallback(
                abi.encodeWithSignature(
                    "onRecoveryStarted(uint8,uint64,address,uint256,address)",
                    uint8(log_.topic1),
                    startedAt,
                    log_.contractAddress,
                    log_.chainId,
                    address(uint160(log_.topic2))
                )
            );
        } else if (log_.topic0 == TOPIC_PROOF_SUBMITTED && log_.contractAddress == originVault) {
            // Event: ProofSubmitted(address indexed prover, uint8 indexed challengeType, uint256 indexed epoch)
            // topic1 = prover, topic2 = challengeType, topic3 = epoch, data = empty
            _requestCallback(
                abi.encodeWithSignature(
                    "onLifeConfirmed(address,uint256,address,uint8,uint256)",
                    log_.contractAddress,
                    log_.chainId,
                    address(uint160(log_.topic1)),
                    uint8(log_.topic2),
                    log_.topic3
                )
            );
        }
    }

    function _requestCallback(bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destinationChainId,
                recipient: destinationReceiver,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload
            })
        );
    }
}
