// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title Reactive Omni base interfaces — mirrored from the official docs
 * @dev   These definitions mirror docs.reactive.network (Reactive Omni):
 *        - IReactive.react(LogRecord memory) with `onlySystem`
 *        - System contract at 0x8888888888888888888888888888888888888888
 *        - subscribe(chainId_, contract_, topic0_..topic3_)
 *        - requestCallbackV_1_0(CallbackConfiguration_V_1_0)
 *        For a production build, replace this file with the official
 *        `@reactive` package — the shapes are identical to what the docs publish.
 */

/// @dev System contract singleton on the Reactive Omni chain.
ISystemContract constant SYSTEM = ISystemContract(0x8888888888888888888888888888888888888888);

/// @dev Wildcard topic filter value (matches any topic slot).
uint256 constant REACTIVE_IGNORE = type(uint256).max;

struct LogRecord {
    uint256 chainId;
    address contractAddress;
    uint256 topic0;
    uint256 topic1;
    uint256 topic2;
    uint256 topic3;
    bytes data;
    uint256 blockNumber;
    uint256 opCode;
    uint256 blockHash;
    uint256 txHash;
    uint256 logIndex;
}

interface IReactive {
    /// @notice Entry point invoked by the Reactive Omni system contract when a
    ///         subscribed event fires on any monitored chain.
    function react(LogRecord memory log_) external;
}

interface ISystemContract {
    enum CallbackVersion {
        V_1_0
    }

    struct CallbackConfiguration_V_1_0 {
        uint256 chainId;   // destination network
        address recipient; // target contract on the destination chain
        uint64 gasLimit;   // execution gas limit
        bytes payload;     // ABI-encoded function call
    }

    function subscribe(
        uint256 chainId_,
        address contract_,
        uint256 topic0_,
        uint256 topic1_,
        uint256 topic2_,
        uint256 topic3_
    ) external;

    function unsubscribe(
        uint256 chainId_,
        address contract_,
        uint256 topic0_,
        uint256 topic1_,
        uint256 topic2_,
        uint256 topic3_
    ) external;

    function requestCallback(CallbackVersion version_, bytes memory config_) external;

    function requestCallbackV_1_0(CallbackConfiguration_V_1_0 memory config_) external;
}

abstract contract AbstractReactive is IReactive {
    /// @dev Only the Reactive Omni system contract may deliver log records.
    modifier onlySystem() {
        require(msg.sender == address(SYSTEM), "CALLER_NOT_SYSTEM");
        _;
    }
}
