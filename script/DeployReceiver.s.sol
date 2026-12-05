// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {RecoveryCallbackReceiver} from "../src/reactive/RecoveryCallbackReceiver.sol";

/**
 * @title DeployReceiver — deploy #3 of 3, on the DESTINATION chain
 *
 * Environment variables:
 *   CALLBACK_SENDER  optional  Reactive Omni callback executor address on this
 *                              chain. Leave EMPTY (0x0) to deploy unguarded first,
 *                              observe one live callback tx's `from` address,
 *                              then owner-set it: setCallbackSender(SENDER).
 *   MIRROR_VAULT     optional  a ProofOfLifeVault on THIS chain that should
 *                              start recovery when the origin alarm lands
 *                              (cross-chain propagation demo). 0x0 = none.
 *
 * Usage:
 *   forge script script/DeployReceiver.s.sol --rpc-url $DEST_RPC --broadcast
 */
contract DeployReceiver is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address callbackSender = vm.envOr("CALLBACK_SENDER", address(0));
        address mirrorVault = vm.envOr("MIRROR_VAULT", address(0));

        vm.startBroadcast(pk);
        RecoveryCallbackReceiver receiver = new RecoveryCallbackReceiver(callbackSender, mirrorVault);
        vm.stopBroadcast();

        console2.log("RecoveryCallbackReceiver deployed:", address(receiver));
        console2.log("  callbackSender:", callbackSender == address(0) ? "UNSET (observe first)" : callbackSender);
        console2.log("  mirrorVault   :", mirrorVault == address(0) ? "none" : mirrorVault);
        console2.log("NEXT: after observing a live callback, run setCallbackSender(...)");
    }
}
