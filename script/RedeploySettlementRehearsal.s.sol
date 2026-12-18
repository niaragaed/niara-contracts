// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {RedeploySettlement} from "./RedeploySettlement.s.sol";

/// @title RedeploySettlementRehearsal
/// @notice A rehearsal, never a deployment: runs both phases of `RedeploySettlement` in ONE
/// dry run against the real state of a supported testnet, so every call of both phases can
/// be read before anything is broadcast.
///
///   forge script script/RedeploySettlementRehearsal.s.sol --sig "run(uint256)" 84532 \
///     --rpc-url base_sepolia --skip-simulation -vvvv
///
/// A dry run keeps no state, so phase 2 can only run in the same execution as phase 1, and
/// the timelock is crossed with a simulated clock jump (`vm.warp`). That is exactly why this
/// script can never be broadcast: on a real chain phase 2 would revert, the wait cannot be
/// skipped. `--skip-simulation` is needed for the same reason (forge's second pass replays
/// each transaction on the node, whose clock did not move).
///
/// @dev Refuses to run when forge is broadcasting or resuming a broadcast (`RehearsalOnly`).
/// It reads the same environment as `RedeploySettlement` (`DEPLOYER_ADDRESS`,
/// `OPERATOR_ADDRESS`, `DEPLOYED_SETTLEMENT_ADDRESS_<chainid>`,
/// `DEPLOYED_ESCROW_ADDRESS_<chainid>`).
contract RedeploySettlementRehearsal is Script {
    error RehearsalOnly();

    /// @notice Rehearses phase 1, the timelock wait and phase 2, and prints the result.
    /// @param expectedChainId The chain this rehearsal is meant for (84532 for Base Sepolia).
    /// @return m The migration as phase 2 leaves it.
    function run(uint256 expectedChainId) external returns (RedeploySettlement.Migration memory m) {
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            revert RehearsalOnly();
        }
        RedeploySettlement redeploy = new RedeploySettlement();
        redeploy.requireChain(expectedChainId);
        RedeploySettlement.Config memory cfg = redeploy.readConfig();
        m = redeploy.readLiveMigration();

        console2.log("== REHEARSAL, never broadcast:", redeploy.chainName(), block.chainid, "==");
        console2.log("Deployer:", cfg.deployer, "| operator:", cfg.operator);
        console2.log("Old NiaraSettlement:", address(m.oldSettlement));
        console2.log("Old P2PEscrow:      ", address(m.oldEscrow));

        console2.log("== Phase 1: deploy the new pair and propose the eight actions ==");
        m = redeploy.deployAndPropose(cfg, m);
        console2.log("New NiaraSettlement:", address(m.newSettlement));
        console2.log("New P2PEscrow:      ", address(m.newEscrow));
        uint256 executeAfter = redeploy.executableAt(cfg, m);
        console2.log("Phase 2 executable from timestamp:", executeAfter);

        // The real wait is the timelock delay in chain time. Only a rehearsal can jump it.
        vm.warp(executeAfter);

        console2.log("== Phase 2: retire the old pair, wire the new one, verify ==");
        redeploy.executeOn(cfg, m);
        console2.log("Migration verified. Executes left:", redeploy.remainingExecutes(cfg, m));
    }
}
