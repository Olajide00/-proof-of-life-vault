// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {ProofOfLifeReactive} from "../src/reactive/ProofOfLifeReactive.sol";

/**
 * @title DeployReactive — deploy #2 of 3, on the REACTIVE OMNI CHAIN
 *
 * Environment variables:
 *   ORIGIN_CHAIN_ID         required  e.g. 11155111 (Sepolia) or 84532 (Base Sepolia)
 *   ORIGIN_VAULT            required  ProofOfLifeVault address on the origin chain
 *   DESTINATION_CHAIN_ID    required  e.g. 84532 (Base Sepolia) or 11155111 (Sepolia)
 *   DESTINATION_RECEIVER    required  RecoveryCallbackReceiver address on the destination chain
 *
 * Usage (run against the Reactive Omni RPC):
 *   forge script script/DeployReactive.s.sol \
 *     --rpc-url $REACTIVE_OMNI_RPC --broadcast
 *   (then fund the deployed reactive contract with REACT for callback costs)
 */
contract DeployReactive is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        uint256 originChainId = vm.envUint("ORIGIN_CHAIN_ID");
        address originVault = vm.envAddress("ORIGIN_VAULT");
        uint256 destinationChainId = vm.envUint("DESTINATION_CHAIN_ID");
        address destinationReceiver = vm.envAddress("DESTINATION_RECEIVER");

        vm.startBroadcast(pk);
        // payable constructor: attach a little REACT if your setup allows
        ProofOfLifeReactive reactive = new ProofOfLifeReactive{value: 0}(
            originChainId,
            originVault,
            destinationChainId,
            destinationReceiver
        );
        vm.stopBroadcast();

        console2.log("ProofOfLifeReactive deployed:", address(reactive));
        console2.log("  watches origin vault :", originVault, "on chain", originChainId);
        console2.log("  callbacks land on    :", destinationReceiver, "on chain", destinationChainId);
        console2.log("Subscribed topic0 (alarm)        :", reactive.TOPIC_RECOVERY_STARTED());
        console2.log("Subscribed topic0 (all-clear)    :", reactive.TOPIC_PROOF_SUBMITTED());
        console2.log("NEXT: send a proof tx on the origin chain and watch react() fire,");
        console2.log("      then the callback tx appear on the destination chain.");
    }
}
