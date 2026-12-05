// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {ProofOfLifeVault} from "../src/ProofOfLifeVault.sol";

/**
 * @title Deploy — arms the ProofOfLifeVault on the ORIGIN chain (deploy #1 of 3)
 *
 * Environment variables (all settable via .env or `export`):
 *   RECOVERY_ADDRESS   required  who inherits when you go silent
 *   TIMEOUT_SECONDS    required  seconds of silence before the switch fires
 *   RECOVERY_MODE      optional  0 = PhasedUnlock (default), 1 = GraceFullTransfer
 *   MODE_DURATION      optional  ramp time / grace window in seconds (default 86400)
 *   SECRET             optional  the Secret challenge pre-image; any string (hashed here).
 *                                Leave empty to disable the Secret challenge (hash = 0).
 *   DUST_AMOUNT_ETH    optional  wei amount for the DustMemo challenge, in ETH units
 *                                (default "0.0001")
 *
 * Usage:
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
 *
 * NOTE: the deploying EOA becomes the vault owner.
 */
contract Deploy is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address recoveryAddress = vm.envAddress("RECOVERY_ADDRESS");
        uint64 timeoutSeconds = uint64(vm.envUint("TIMEOUT_SECONDS"));
        uint8 recoveryModeRaw = uint8(vm.envOr("RECOVERY_MODE", uint256(0)));
        uint64 modeDuration = uint64(vm.envOr("MODE_DURATION", uint256(86_400)));
        uint256 dustAmount = vm.parseEther(vm.envOr("DUST_AMOUNT_ETH", string("0.0001")));

        // Pre-commit the secret hash OFF-CHAIN-SAFE: only the hash goes on-chain.
        bytes32 secretHash = bytes32(0);
        if (vm.envOr("SECRET", string("")) != "") {
            secretHash = keccak256(bytes(vm.envString("SECRET")));
        }

        require(recoveryModeRaw <= 1, "RECOVERY_MODE must be 0 or 1");
        ProofOfLifeVault.RecoveryMode mode = ProofOfLifeVault.RecoveryMode(recoveryModeRaw);
        if (mode == ProofOfLifeVault.RecoveryMode.GraceFullTransfer && modeDuration == 0) {
            revert("GraceFullTransfer needs MODE_DURATION > 0");
        }

        vm.startBroadcast(pk);
        ProofOfLifeVault vault = new ProofOfLifeVault(
            recoveryAddress,
            timeoutSeconds,
            mode,
            modeDuration,
            secretHash,
            dustAmount
        );
        vm.stopBroadcast();

        console2.log("ProofOfLifeVault deployed:", address(vault));
        console2.log("  owner            :", msg.sender);
        console2.log("  recoveryAddress  :", recoveryAddress);
        console2.log("  timeout (seconds):", timeoutSeconds);
        console2.log("  recoveryMode     :", recoveryModeRaw == 0 ? "PhasedUnlock" : "GraceFullTransfer");
        console2.log("  modeDuration (s) :", modeDuration);
        console2.log("  dustAmount (wei) :", dustAmount);
        console2.log("  secret armed     :", secretHash != bytes32(0));
        console2.log("NEXT: deposit funds, then watch the countdown in ui/index.html.");
        console2.log("NEXT: after the Reactive contracts are deployed, set the callback");
        console2.log("      executor with vault.setReactiveCallbackSender(SENDER).");
    }
}
