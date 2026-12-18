// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Script.sol";
import {NiaraScriptBase} from "./NiaraScriptBase.sol";
import {NiaraSettlement} from "../src/NiaraSettlement.sol";
import {CashbackDistributor} from "../src/CashbackDistributor.sol";
import {ListingRegistry} from "../src/ListingRegistry.sol";
import {P2PEscrow} from "../src/P2PEscrow.sol";

/// @title RedeploySettlement
/// @notice Replaces a live NiaraSettlement and its P2PEscrow with new ones built from the
/// current sources, on the SAME ListingRegistry, CashbackDistributor and fee token, and
/// retires the old pair for good. Two live settlement contracts are never allowed: the old
/// pair stops trading before the new one starts, and the deployer gives up its admin role
/// on the old NiaraSettlement, so nobody can ever re-enable it.
///
/// Why the escrow is replaced too: `P2PEscrow.settlement` is immutable and the escrow reads
/// the fee, the fee token and the CashbackDistributor from it. Keeping the old escrow would
/// keep the old NiaraSettlement in use.
///
/// Two phases, because every role change goes through the timelock (CLAUDE.md):
///
/// PHASE 1, `run(chainId)`: deploys the new NiaraSettlement and P2PEscrow (same fee,
/// fee token, registry, distributor and timelock delays as the old pair) and PROPOSES eight
/// actions:
///   new wiring
///     1. SETTLEMENT_ROLE on the distributor        -> new NiaraSettlement
///     2. ESCROW_ROLE on the distributor            -> new P2PEscrow
///     3. SETTLEMENT_OPERATOR_ROLE (new settlement) -> the operator
///     4. the registry's settlement link            -> new NiaraSettlement
///   retirement of the old pair
///     5. revoke SETTLEMENT_ROLE from the old NiaraSettlement (distributor)
///     6. revoke ESCROW_ROLE from the old P2PEscrow (distributor)
///     7. revoke SETTLEMENT_OPERATOR_ROLE from the operator (old settlement)
///     8. revoke DEFAULT_ADMIN_ROLE from the deployer (old settlement)
/// Nothing changes until phase 2: the old pair keeps trading during the timelock.
///
/// PHASE 2, `executeRedeploy(chainId)`: once the timelock has really elapsed, executes the
/// eight actions in a fixed order: first 7, 5 and 6 (the old pair can no longer trade), then
/// 1 to 4 (the new pair can), then checks the new wiring, and only then 8. Safe to run again
/// if it stopped halfway: steps already done are skipped. Broadcast it with `--slow`, so
/// forge sends each transaction only after the previous one succeeded on-chain: 8 must never
/// be mined after a step that failed.
///
/// `verify(chainId)`: read-only check of a finished migration.
///
/// What stays with the old pair: the old P2PEscrow keeps its admin and treasury (the
/// deployer), so stray tokens can still be swept, and its `cancelDeal`/`expireDeal` read
/// nothing this migration changes, so every deposit there can always be refunded. Its
/// `acceptDeal` reverts once ESCROW_ROLE is revoked. Its `openDeal` cannot be switched off:
/// a deal opened there after the migration can only be refunded.
///
/// What does not carry over: the replay guard (`settledMatches`) starts empty on the new
/// NiaraSettlement, and allowances are per spender, so every trader approves the new
/// contracts again. See the README, "Redeploying NiaraSettlement".
///
/// Every entry point takes the chain id it is meant for and reverts `WrongChain` on any
/// other, on top of the five-testnet guard. Signers: the deployer, named by address
/// (`DEPLOYER_ADDRESS`) and signed with a Foundry keystore (`--account`). This script never
/// reads a private key.
contract RedeploySettlement is NiaraScriptBase {
    struct Config {
        /// @dev Admin of every contract; signs both phases and becomes the admin of the new pair.
        address deployer;
        /// @dev SETTLEMENT_OPERATOR_ROLE: revoked on the old NiaraSettlement, granted on the new.
        address operator;
    }

    /// @notice The contracts a migration touches.
    struct Migration {
        /// @dev Kept: read from the old NiaraSettlement.
        ListingRegistry registry;
        CashbackDistributor distributor;
        address feeToken;
        /// @dev Retired.
        NiaraSettlement oldSettlement;
        P2PEscrow oldEscrow;
        /// @dev Deployed by phase 1; zero before.
        NiaraSettlement newSettlement;
        P2PEscrow newEscrow;
    }

    /// @notice Number of timelocked proposals phase 1 makes.
    uint256 public constant PROPOSALS = 8;

    // Gas budgets for the preflight, in forge's own estimate (before the multiplier).
    /// @notice Gas budget of the deployer's phase 1 (two creations and eight proposals).
    /// Dry run against Base Sepolia (2026-12-18): gas limits summing to 6,632,843 at the
    /// default 130% multiplier, i.e. about 5.10M gas of forge's own estimate.
    uint256 public constant PHASE1_DEPLOYER_GAS = 6_000_000;
    /// @notice Gas budget of one phase 2 execute (a role grant or revocation, or the
    /// registry link). The same figure as `DeployNiara.WIRING_EXECUTE_GAS`.
    uint256 public constant EXECUTE_GAS = 75_000;

    error WrongChain(uint256 expected, uint256 actual);
    error ZeroConfigAddress(string what);
    error AlreadyRedeployed(address newSettlement);
    error NotRedeployedYet();
    error NotReplaceable(string what);
    error MigrationMismatch(string what);
    error UnexpectedFee(uint16 oldFeeBps, uint16 newFeeBps);
    error TimelockStillRunning(uint256 executeAfter, uint256 nowTimestamp);
    error MigrationIncomplete(string what);

    // ── Entry points ───────────────────────────────────────────────────────────────────

    /// @notice PHASE 1: deploys the new pair and proposes the eight actions. Reads the live
    /// pair from `DEPLOYED_SETTLEMENT_ADDRESS_<chainid>` and `DEPLOYED_ESCROW_ADDRESS_<chainid>`.
    /// Refuses to run again once `REDEPLOYED_SETTLEMENT_ADDRESS_<chainid>` is set.
    /// @param expectedChainId The chain this run is meant for (84532 for Base Sepolia).
    /// @return m The migration, with the new pair.
    function run(uint256 expectedChainId) external returns (Migration memory m) {
        requireChain(expectedChainId);
        Config memory cfg = readConfig();
        address redeployed = vm.envOr(deployedVar("REDEPLOYED_SETTLEMENT_ADDRESS"), address(0));
        if (redeployed != address(0)) revert AlreadyRedeployed(redeployed);
        m = readLiveMigration();
        _logConfig(cfg, m);
        _preflight("redeploy phase 1", phase1GasNeeds(cfg));
        m = deployAndPropose(cfg, m);
        _logPhase1(cfg, m);
    }

    /// @notice PHASE 2: retires the old pair and wires the new one. Only succeeds once the
    /// timelock delay has really passed since phase 1.
    /// @param expectedChainId The chain this run is meant for.
    function executeRedeploy(uint256 expectedChainId) external {
        requireChain(expectedChainId);
        Config memory cfg = readConfig();
        Migration memory m = readMigration();
        _logConfig(cfg, m);
        _preflight("redeploy phase 2", phase2GasNeeds(cfg, m));
        executeOn(cfg, m);
        console2.log("Old pair retired, new pair wired and verified on", chainName());
        console2.log("Now point DEPLOYED_SETTLEMENT_ADDRESS and DEPLOYED_ESCROW_ADDRESS at the new pair.");
    }

    /// @notice Read-only: checks that the migration in the environment is complete. Reverts
    /// with the first thing that is not.
    /// @param expectedChainId The chain this check is meant for.
    function verify(uint256 expectedChainId) external view {
        requireChain(expectedChainId);
        verifyMigration(readConfig(), readMigration());
        console2.log("Redeploy verified on", chainName());
    }

    // ── Configuration ──────────────────────────────────────────────────────────────────

    /// @notice Reverts unless the current chain is one of the five supported testnets AND
    /// the one the caller named.
    /// @param expectedChainId The chain id the caller expects.
    function requireChain(uint256 expectedChainId) public view {
        _requireSupportedChain();
        if (block.chainid != expectedChainId) revert WrongChain(expectedChainId, block.chainid);
    }

    /// @notice Reads the signers from the environment (`DEPLOYER_ADDRESS`, and
    /// `OPERATOR_ADDRESS`, which defaults to the deployer, as in `Deploy.s.sol`).
    /// @return cfg The configuration.
    function readConfig() public view returns (Config memory cfg) {
        cfg.deployer = vm.envAddress("DEPLOYER_ADDRESS");
        cfg.operator = vm.envOr("OPERATOR_ADDRESS", cfg.deployer);
    }

    /// @notice The live pair of the current chain, from `DEPLOYED_SETTLEMENT_ADDRESS_<chainid>`
    /// and `DEPLOYED_ESCROW_ADDRESS_<chainid>`, with no new pair.
    /// @return m The migration before phase 1.
    function readLiveMigration() public view returns (Migration memory m) {
        return resolveMigration(
            vm.envAddress(deployedVar("DEPLOYED_SETTLEMENT_ADDRESS")),
            vm.envAddress(deployedVar("DEPLOYED_ESCROW_ADDRESS")),
            address(0),
            address(0)
        );
    }

    /// @notice The old pair (`DEPLOYED_SETTLEMENT_ADDRESS_<chainid>`,
    /// `DEPLOYED_ESCROW_ADDRESS_<chainid>`) and the new pair phase 1 deployed
    /// (`REDEPLOYED_SETTLEMENT_ADDRESS_<chainid>`, `REDEPLOYED_ESCROW_ADDRESS_<chainid>`).
    /// @return m The migration.
    function readMigration() public view returns (Migration memory m) {
        return resolveMigration(
            vm.envAddress(deployedVar("DEPLOYED_SETTLEMENT_ADDRESS")),
            vm.envAddress(deployedVar("DEPLOYED_ESCROW_ADDRESS")),
            vm.envAddress(deployedVar("REDEPLOYED_SETTLEMENT_ADDRESS")),
            vm.envAddress(deployedVar("REDEPLOYED_ESCROW_ADDRESS"))
        );
    }

    /// @notice Builds the migration from the two pairs, reading the shared contracts from
    /// the old NiaraSettlement (so they cannot be mistyped), and checks that the pieces
    /// belong together. Pass zero for both new addresses before phase 1.
    /// @param oldSettlement The NiaraSettlement being retired.
    /// @param oldEscrow The P2PEscrow being retired.
    /// @param newSettlement The NiaraSettlement phase 1 deployed, or zero.
    /// @param newEscrow The P2PEscrow phase 1 deployed, or zero.
    /// @return m The migration.
    function resolveMigration(address oldSettlement, address oldEscrow, address newSettlement, address newEscrow)
        public
        view
        returns (Migration memory m)
    {
        if (oldSettlement.code.length == 0) revert NotAContract("old NiaraSettlement", oldSettlement);
        if (oldEscrow.code.length == 0) revert NotAContract("old P2PEscrow", oldEscrow);
        m.oldSettlement = NiaraSettlement(oldSettlement);
        m.oldEscrow = P2PEscrow(oldEscrow);
        m.registry = ListingRegistry(address(m.oldSettlement.listingRegistry()));
        m.distributor = CashbackDistributor(address(m.oldSettlement.cashbackDistributor()));
        m.feeToken = m.oldSettlement.feeToken();
        if (address(m.oldEscrow.settlement()) != oldSettlement) revert MigrationMismatch("old escrow.settlement");
        if (address(m.distributor.listingRegistry()) != address(m.registry)) {
            revert MigrationMismatch("distributor.registry");
        }
        if (newSettlement == address(0) && newEscrow == address(0)) return m;

        if (newSettlement.code.length == 0) revert NotAContract("new NiaraSettlement", newSettlement);
        if (newEscrow.code.length == 0) revert NotAContract("new P2PEscrow", newEscrow);
        if (newSettlement == oldSettlement) revert MigrationMismatch("new settlement is the old one");
        if (newEscrow == oldEscrow) revert MigrationMismatch("new escrow is the old one");
        m.newSettlement = NiaraSettlement(newSettlement);
        m.newEscrow = P2PEscrow(newEscrow);
        if (address(m.newSettlement.listingRegistry()) != address(m.registry)) {
            revert MigrationMismatch("new settlement.registry");
        }
        if (address(m.newSettlement.cashbackDistributor()) != address(m.distributor)) {
            revert MigrationMismatch("new settlement.distributor");
        }
        if (m.newSettlement.feeToken() != m.feeToken) revert MigrationMismatch("new settlement.feeToken");
        if (address(m.newEscrow.settlement()) != newSettlement) revert MigrationMismatch("new escrow.settlement");
    }

    function _validate(Config memory cfg) internal pure {
        if (cfg.deployer == address(0)) revert ZeroConfigAddress("deployer");
        if (cfg.operator == address(0)) revert ZeroConfigAddress("operator");
    }

    // ── Phase 1 ────────────────────────────────────────────────────────────────────────

    /// @notice Reverts `NotReplaceable` unless the old pair is the live one and the
    /// configuration matches it: the registry links the old NiaraSettlement, the distributor
    /// trusts the old pair, the operator holds its role on the old NiaraSettlement and the
    /// deployer is the admin every proposal needs. Reverts `AlreadyRedeployed` if `m` already
    /// has a new pair.
    /// @param cfg The configuration.
    /// @param m The migration before phase 1.
    function checkReplaceable(Config memory cfg, Migration memory m) public view {
        if (address(m.newSettlement) != address(0)) revert AlreadyRedeployed(address(m.newSettlement));
        if (address(m.registry.settlement()) != address(m.oldSettlement)) {
            revert NotReplaceable("registry is not linked to the old NiaraSettlement");
        }
        if (!m.distributor.hasRole(m.distributor.SETTLEMENT_ROLE(), address(m.oldSettlement))) {
            revert NotReplaceable("old NiaraSettlement lacks SETTLEMENT_ROLE");
        }
        if (!m.distributor.hasRole(m.distributor.ESCROW_ROLE(), address(m.oldEscrow))) {
            revert NotReplaceable("old P2PEscrow lacks ESCROW_ROLE");
        }
        if (!m.oldSettlement.hasRole(m.oldSettlement.SETTLEMENT_OPERATOR_ROLE(), cfg.operator)) {
            revert NotReplaceable("operator lacks SETTLEMENT_OPERATOR_ROLE on the old NiaraSettlement");
        }
        bytes32 adminRole = m.oldSettlement.DEFAULT_ADMIN_ROLE();
        if (!m.oldSettlement.hasRole(adminRole, cfg.deployer)) {
            revert NotReplaceable("deployer is not the old NiaraSettlement's admin");
        }
        if (!m.distributor.hasRole(adminRole, cfg.deployer)) {
            revert NotReplaceable("deployer is not the distributor's admin");
        }
        if (!m.registry.hasRole(adminRole, cfg.deployer)) revert NotReplaceable("deployer is not the registry's admin");
    }

    /// @notice Deploys the new pair and proposes the eight actions, all signed by
    /// `cfg.deployer`. Grants and revokes nothing: the old pair stays live until phase 2.
    /// @param cfg The configuration.
    /// @param m The migration before phase 1 (from `resolveMigration` with no new pair).
    /// @return The migration with the new pair.
    function deployAndPropose(Config memory cfg, Migration memory m) public returns (Migration memory) {
        _requireSupportedChain();
        _validate(cfg);
        checkReplaceable(cfg, m);

        bytes32 settlementRole = m.distributor.SETTLEMENT_ROLE();
        bytes32 escrowRole = m.distributor.ESCROW_ROLE();
        bytes32 operatorRole = m.oldSettlement.SETTLEMENT_OPERATOR_ROLE();
        bytes32 adminRole = m.oldSettlement.DEFAULT_ADMIN_ROLE();
        uint16 oldFeeBps = m.oldSettlement.feeBps();
        uint256 settlementDelay = m.oldSettlement.timelockDelay();
        uint256 escrowDelay = m.oldEscrow.timelockDelay();

        vm.startBroadcast(cfg.deployer);

        m.newSettlement = new NiaraSettlement(
            cfg.deployer, address(m.distributor), address(m.registry), m.feeToken, settlementDelay
        );
        m.newEscrow = new P2PEscrow(cfg.deployer, address(m.newSettlement), address(m.registry), escrowDelay);
        // The fee is not proposed: the new contract starts at its default (50 bps, the cap),
        // which must be what the old one charges.
        uint16 newFeeBps = m.newSettlement.feeBps();
        if (newFeeBps != oldFeeBps) revert UnexpectedFee(oldFeeBps, newFeeBps);

        // The new wiring.
        m.distributor.proposeGrantRole(settlementRole, address(m.newSettlement));
        m.distributor.proposeGrantRole(escrowRole, address(m.newEscrow));
        m.newSettlement.proposeGrantRole(operatorRole, cfg.operator);
        m.registry.proposeSetSettlement(address(m.newSettlement));
        // The retirement of the old pair.
        m.distributor.proposeRevokeRole(settlementRole, address(m.oldSettlement));
        m.distributor.proposeRevokeRole(escrowRole, address(m.oldEscrow));
        m.oldSettlement.proposeRevokeRole(operatorRole, cfg.operator);
        m.oldSettlement.proposeRevokeRole(adminRole, cfg.deployer);

        vm.stopBroadcast();
        return m;
    }

    /// @notice What phase 1 needs from each signing wallet: only the deployer signs.
    /// @param cfg The configuration.
    /// @return needs One entry, the deployer's.
    function phase1GasNeeds(Config memory cfg) public pure returns (GasNeed[] memory needs) {
        needs = new GasNeed[](1);
        needs[0] = GasNeed("deployer", cfg.deployer, PHASE1_DEPLOYER_GAS, 0, 0, 0);
    }

    // ── Phase 2 ────────────────────────────────────────────────────────────────────────

    /// @notice Executes the eight proposals, signed by `cfg.deployer`: first the old pair
    /// loses every role it trades with, then the new pair gets them, then the new wiring is
    /// checked, and only then the deployer gives up its admin role on the old NiaraSettlement
    /// (irreversible). Steps already done are skipped, so a run that stopped halfway can
    /// simply be repeated. Ends with `verifyMigration`.
    /// @param cfg The same configuration phase 1 used.
    /// @param m The migration with the new pair.
    function executeOn(Config memory cfg, Migration memory m) public {
        _requireSupportedChain();
        _validate(cfg);
        if (address(m.newSettlement) == address(0)) revert NotRedeployedYet();
        uint256 executeAfter = executableAt(cfg, m);
        if (block.timestamp < executeAfter) revert TimelockStillRunning(executeAfter, block.timestamp);

        bytes32 settlementRole = m.distributor.SETTLEMENT_ROLE();
        bytes32 escrowRole = m.distributor.ESCROW_ROLE();
        bytes32 operatorRole = m.oldSettlement.SETTLEMENT_OPERATOR_ROLE();
        bytes32 adminRole = m.oldSettlement.DEFAULT_ADMIN_ROLE();
        address oldSettlement = address(m.oldSettlement);
        address oldEscrow = address(m.oldEscrow);
        address newSettlement = address(m.newSettlement);
        address newEscrow = address(m.newEscrow);

        vm.startBroadcast(cfg.deployer);
        // 1. Retire the old pair first, so the old and the new contracts can never both trade.
        // The operator goes first: from then on the old NiaraSettlement cannot settle.
        if (m.oldSettlement.hasRole(operatorRole, cfg.operator)) {
            m.oldSettlement.executeRevokeRole(operatorRole, cfg.operator);
        }
        if (m.distributor.hasRole(settlementRole, oldSettlement)) {
            m.distributor.executeRevokeRole(settlementRole, oldSettlement);
        }
        if (m.distributor.hasRole(escrowRole, oldEscrow)) m.distributor.executeRevokeRole(escrowRole, oldEscrow);

        // 2. Wire the new pair.
        if (!m.distributor.hasRole(settlementRole, newSettlement)) {
            m.distributor.executeGrantRole(settlementRole, newSettlement);
        }
        if (!m.distributor.hasRole(escrowRole, newEscrow)) m.distributor.executeGrantRole(escrowRole, newEscrow);
        if (!m.newSettlement.hasRole(operatorRole, cfg.operator)) {
            m.newSettlement.executeGrantRole(operatorRole, cfg.operator);
        }
        if (address(m.registry.settlement()) != newSettlement) m.registry.executeSetSettlement(newSettlement);
        vm.stopBroadcast();

        // 3. Never give up the old admin before the new pair is fully wired: until then a
        // failed step can still be fixed on the old contract. This check is a read in forge's
        // local run: if it fails the script reverts and forge broadcasts nothing at all. On-chain
        // the admin is protected by its revoke being the last transaction, broadcast with --slow,
        // which stops at the first one that fails.
        _verifyNewWiring(cfg, m);

        // 4. Last, and irreversible: nobody can ever grant a role on the old NiaraSettlement
        // again, so it can never be re-enabled.
        vm.startBroadcast(cfg.deployer);
        if (m.oldSettlement.hasRole(adminRole, cfg.deployer)) m.oldSettlement.executeRevokeRole(adminRole, cfg.deployer);
        vm.stopBroadcast();

        verifyMigration(cfg, m);
    }

    /// @notice What phase 2 still needs from the deployer, counting only the executes
    /// `executeOn` would still send (it skips what is already done).
    /// @param cfg The phase 1 configuration.
    /// @param m The migration with the new pair.
    /// @return needs One entry, the deployer's.
    function phase2GasNeeds(Config memory cfg, Migration memory m) public view returns (GasNeed[] memory needs) {
        needs = new GasNeed[](1);
        needs[0] = GasNeed("deployer", cfg.deployer, remainingExecutes(cfg, m) * EXECUTE_GAS, 0, 0, 0);
    }

    /// @notice How many of the eight executes are still to be sent.
    /// @param cfg The phase 1 configuration.
    /// @param m The migration with the new pair.
    /// @return executes Between 0 (migration done) and `PROPOSALS`.
    function remainingExecutes(Config memory cfg, Migration memory m) public view returns (uint256 executes) {
        bytes32 settlementRole = m.distributor.SETTLEMENT_ROLE();
        bytes32 escrowRole = m.distributor.ESCROW_ROLE();
        bytes32 operatorRole = m.oldSettlement.SETTLEMENT_OPERATOR_ROLE();
        if (m.oldSettlement.hasRole(operatorRole, cfg.operator)) executes++;
        if (m.distributor.hasRole(settlementRole, address(m.oldSettlement))) executes++;
        if (m.distributor.hasRole(escrowRole, address(m.oldEscrow))) executes++;
        if (!m.distributor.hasRole(settlementRole, address(m.newSettlement))) executes++;
        if (!m.distributor.hasRole(escrowRole, address(m.newEscrow))) executes++;
        if (!m.newSettlement.hasRole(operatorRole, cfg.operator)) executes++;
        if (address(m.registry.settlement()) != address(m.newSettlement)) executes++;
        if (m.oldSettlement.hasRole(m.oldSettlement.DEFAULT_ADMIN_ROLE(), cfg.deployer)) executes++;
    }

    /// @notice Earliest timestamp at which every pending proposal of phase 1 can execute
    /// (0 if none is pending).
    /// @param cfg The phase 1 configuration.
    /// @param m The migration with the new pair.
    /// @return executeAfter The latest `executeAfter` among the pending proposals.
    function executableAt(Config memory cfg, Migration memory m) public view returns (uint256 executeAfter) {
        bytes32 settlementRole = m.distributor.SETTLEMENT_ROLE();
        bytes32 escrowRole = m.distributor.ESCROW_ROLE();
        bytes32 operatorRole = m.oldSettlement.SETTLEMENT_OPERATOR_ROLE();
        bytes32 adminRole = m.oldSettlement.DEFAULT_ADMIN_ROLE();
        uint256[PROPOSALS] memory pending = [
            m.distributor.pendingActions(
                keccak256(abi.encode("GRANT_ROLE", settlementRole, address(m.newSettlement)))
            ),
            m.distributor.pendingActions(keccak256(abi.encode("GRANT_ROLE", escrowRole, address(m.newEscrow)))),
            m.newSettlement.pendingActions(keccak256(abi.encode("GRANT_ROLE", operatorRole, cfg.operator))),
            m.registry.pendingActions(keccak256(abi.encode("SET_SETTLEMENT", address(m.newSettlement)))),
            m.distributor.pendingActions(
                keccak256(abi.encode("REVOKE_ROLE", settlementRole, address(m.oldSettlement)))
            ),
            m.distributor.pendingActions(keccak256(abi.encode("REVOKE_ROLE", escrowRole, address(m.oldEscrow)))),
            m.oldSettlement.pendingActions(keccak256(abi.encode("REVOKE_ROLE", operatorRole, cfg.operator))),
            m.oldSettlement.pendingActions(keccak256(abi.encode("REVOKE_ROLE", adminRole, cfg.deployer)))
        ];
        for (uint256 i = 0; i < pending.length; i++) {
            if (pending[i] > executeAfter) executeAfter = pending[i];
        }
    }

    /// @notice Checks that the migration is complete: the new pair is wired and the old pair
    /// is retired. Reverts `MigrationIncomplete` naming the first thing that is not as
    /// expected (`NotRedeployedYet` without a new pair).
    /// @param cfg The configuration.
    /// @param m The migration with the new pair.
    function verifyMigration(Config memory cfg, Migration memory m) public view {
        if (address(m.newSettlement) == address(0)) revert NotRedeployedYet();
        _verifyNewWiring(cfg, m);
        if (m.distributor.hasRole(m.distributor.SETTLEMENT_ROLE(), address(m.oldSettlement))) {
            revert MigrationIncomplete("old NiaraSettlement still holds SETTLEMENT_ROLE");
        }
        if (m.distributor.hasRole(m.distributor.ESCROW_ROLE(), address(m.oldEscrow))) {
            revert MigrationIncomplete("old P2PEscrow still holds ESCROW_ROLE");
        }
        if (m.oldSettlement.hasRole(m.oldSettlement.SETTLEMENT_OPERATOR_ROLE(), cfg.operator)) {
            revert MigrationIncomplete("operator still holds SETTLEMENT_OPERATOR_ROLE on the old NiaraSettlement");
        }
        if (m.oldSettlement.hasRole(m.oldSettlement.DEFAULT_ADMIN_ROLE(), cfg.deployer)) {
            revert MigrationIncomplete("deployer is still the old NiaraSettlement's admin");
        }
    }

    /// @dev The new pair's half of `verifyMigration`.
    function _verifyNewWiring(Config memory cfg, Migration memory m) internal view {
        if (m.newSettlement.feeBps() != m.oldSettlement.feeBps()) {
            revert MigrationIncomplete("new fee differs from the old one");
        }
        if (!m.distributor.hasRole(m.distributor.SETTLEMENT_ROLE(), address(m.newSettlement))) {
            revert MigrationIncomplete("SETTLEMENT_ROLE -> new NiaraSettlement");
        }
        if (!m.distributor.hasRole(m.distributor.ESCROW_ROLE(), address(m.newEscrow))) {
            revert MigrationIncomplete("ESCROW_ROLE -> new P2PEscrow");
        }
        if (!m.newSettlement.hasRole(m.newSettlement.SETTLEMENT_OPERATOR_ROLE(), cfg.operator)) {
            revert MigrationIncomplete("SETTLEMENT_OPERATOR_ROLE -> operator on the new NiaraSettlement");
        }
        if (address(m.registry.settlement()) != address(m.newSettlement)) {
            revert MigrationIncomplete("ListingRegistry.settlement -> new NiaraSettlement");
        }
        bytes32 adminRole = m.newSettlement.DEFAULT_ADMIN_ROLE();
        if (!m.newSettlement.hasRole(adminRole, cfg.deployer)) {
            revert MigrationIncomplete("deployer is not the new NiaraSettlement's admin");
        }
        if (!m.newEscrow.hasRole(adminRole, cfg.deployer)) {
            revert MigrationIncomplete("deployer is not the new P2PEscrow's admin");
        }
    }

    // ── Logs ───────────────────────────────────────────────────────────────────────────

    function _logConfig(Config memory cfg, Migration memory m) internal view {
        console2.log("Chain:", chainName(), block.chainid);
        console2.log("Deployer and admin:", cfg.deployer);
        console2.log("Settlement operator:", cfg.operator);
        console2.log("ListingRegistry (kept):    ", address(m.registry));
        console2.log("CashbackDistributor (kept):", address(m.distributor));
        console2.log("Fee token (kept):          ", m.feeToken);
        console2.log("Old NiaraSettlement (retired):", address(m.oldSettlement));
        console2.log("Old P2PEscrow (retired):      ", address(m.oldEscrow));
        if (address(m.newSettlement) != address(0)) {
            console2.log("New NiaraSettlement:", address(m.newSettlement));
            console2.log("New P2PEscrow:      ", address(m.newEscrow));
        }
    }

    function _logPhase1(Config memory cfg, Migration memory m) internal view {
        console2.log("");
        console2.log("== Deployed (copy the two REDEPLOYED_ lines into your local .env) ==");
        console2.log(string.concat(deployedVar("REDEPLOYED_SETTLEMENT_ADDRESS"), "=", vm.toString(address(m.newSettlement))));
        console2.log(string.concat(deployedVar("REDEPLOYED_ESCROW_ADDRESS"), "=", vm.toString(address(m.newEscrow))));
        console2.log("");
        console2.log("== Next step ==");
        console2.log("Eight actions proposed. Phase 2 can execute from this timestamp on:", executableAt(cfg, m));
        console2.log(
            string.concat(
                'forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" ',
                vm.toString(block.chainid),
                " --rpc-url <alias> --account <keystore> --broadcast --slow"
            )
        );
    }
}
