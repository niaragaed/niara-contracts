// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {DeployNiara} from "../../script/Deploy.s.sol";
import {DemoNiaraFlows} from "../../script/Demo.s.sol";
import {LocalSimulation} from "../../script/LocalSimulation.s.sol";
import {NiaraScriptBase} from "../../script/NiaraScriptBase.sol";
import {RedeploySettlement} from "../../script/RedeploySettlement.s.sol";
import {RedeploySettlementRehearsal} from "../../script/RedeploySettlementRehearsal.s.sol";
import {NiaraSettlement} from "../../src/NiaraSettlement.sol";
import {P2PEscrow} from "../../src/P2PEscrow.sol";
import {ListingRegistry} from "../../src/ListingRegistry.sol";
import {CashbackDistributor} from "../../src/CashbackDistributor.sol";
import {TimelockedAccessControl} from "../../src/governance/TimelockedAccessControl.sol";

/// @notice Runs `script/RedeploySettlement.s.sol` in-process on top of a deployment made by
/// `script/Deploy.s.sol` (both phases). Inside a test `vm.startBroadcast(address)` behaves
/// like a prank, so every step runs as the deployer and fails if it lacks a role: this checks
/// the script's logic, it sends nothing.
contract RedeploySettlementScriptTest is Test {
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint256 internal constant HYPEREVM_TESTNET = 998;

    bytes32 internal constant ROLE_GRANTED = keccak256("RoleGranted(bytes32,address,address)");
    bytes32 internal constant ROLE_REVOKED = keccak256("RoleRevoked(bytes32,address,address)");
    bytes32 internal constant SETTLEMENT_CHANGED = keccak256("SettlementChanged(address,address)");

    DeployNiara internal deployScript;
    DemoNiaraFlows internal demo;
    RedeploySettlement internal redeploy;
    DemoNiaraFlows.Roles internal roles;
    NiaraScriptBase.Deployment internal d;
    RedeploySettlement.Config internal cfg;

    bytes32 internal settlementRole;
    bytes32 internal escrowRole;
    bytes32 internal operatorRole;
    bytes32 internal constant ADMIN_ROLE = 0x00;

    /// @dev The deployer's nonce once setUp has broadcast both deploy phases.
    uint64 internal deployerNonceAfterSetUp;

    function setUp() public {
        vm.chainId(BASE_SEPOLIA);
        deployScript = new DeployNiara();
        demo = new DemoNiaraFlows();
        redeploy = new RedeploySettlement();

        roles = DemoNiaraFlows.Roles({
            deployer: makeAddr("deployer"),
            listingAuthority: makeAddr("listingAuthority"),
            operator: makeAddr("operator"),
            issuer: makeAddr("issuer"),
            investorA: makeAddr("investorA"),
            investorB: makeAddr("investorB")
        });
        DeployNiara.Config memory deployCfg = DeployNiara.Config({
            deployer: roles.deployer,
            listingAuthority: roles.listingAuthority,
            operator: roles.operator,
            timelockDelay: 1 hours,
            cashbackBps: 2_000
        });
        d = deployScript.deployAndPropose(deployCfg);
        vm.warp(block.timestamp + deployCfg.timelockDelay);
        deployScript.executeWiringOn(deployCfg, d);
        deployerNonceAfterSetUp = vm.getNonce(roles.deployer);

        cfg = RedeploySettlement.Config({deployer: roles.deployer, operator: roles.operator});
        settlementRole = d.distributor.SETTLEMENT_ROLE();
        escrowRole = d.distributor.ESCROW_ROLE();
        operatorRole = d.settlement.SETTLEMENT_OPERATOR_ROLE();
    }

    // ── Helpers ────────────────────────────────────────────────────────────────────────

    /// @dev Some forge versions (1.3.5 among them) read a broadcaster's nonce as 0 when a
    /// test starts, although setUp broadcast from it; a new deployment from the same wallet
    /// would then collide with the first mock token. See DemoScriptTest.
    function _restoreDeployerNonce() internal {
        if (vm.getNonce(roles.deployer) < deployerNonceAfterSetUp) {
            vm.setNonce(roles.deployer, deployerNonceAfterSetUp);
        }
    }

    function _live() internal view returns (RedeploySettlement.Migration memory) {
        return redeploy.resolveMigration(address(d.settlement), address(d.escrow), address(0), address(0));
    }

    function _phase1() internal returns (RedeploySettlement.Migration memory m) {
        _restoreDeployerNonce();
        m = redeploy.deployAndPropose(cfg, _live());
    }

    function _bothPhases() internal returns (RedeploySettlement.Migration memory m) {
        m = _phase1();
        vm.warp(redeploy.executableAt(cfg, m));
        redeploy.executeOn(cfg, m);
    }

    /// @dev The deployment as the demo sees it once the new pair has replaced the old one.
    function _asDeployment(RedeploySettlement.Migration memory m)
        internal
        view
        returns (NiaraScriptBase.Deployment memory nd)
    {
        nd = d;
        nd.settlement = m.newSettlement;
        nd.escrow = m.newEscrow;
    }

    /// @dev Proposes `role` -> `account` on `target` as the deployer, waits the delay and
    /// executes it: a role change outside the script, through the timelock.
    function _grantThroughTimelock(TimelockedAccessControl target, bytes32 role, address account) internal {
        vm.prank(roles.deployer);
        target.proposeGrantRole(role, account);
        vm.warp(block.timestamp + target.timelockDelay());
        vm.prank(roles.deployer);
        target.executeGrantRole(role, account);
    }

    function _revokeThroughTimelock(TimelockedAccessControl target, bytes32 role, address account) internal {
        vm.prank(roles.deployer);
        target.proposeRevokeRole(role, account);
        vm.warp(block.timestamp + target.timelockDelay());
        vm.prank(roles.deployer);
        target.executeRevokeRole(role, account);
    }

    function _mismatch(string memory what) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(RedeploySettlement.MigrationMismatch.selector, what);
    }

    function _notReplaceable(string memory what) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(RedeploySettlement.NotReplaceable.selector, what);
    }

    function _incomplete(string memory what) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(RedeploySettlement.MigrationIncomplete.selector, what);
    }

    function _unauthorized(address account, bytes32 role) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role);
    }

    /// @dev Index in `logs` of the first event `topic0` emitted by `emitter` whose first two
    /// indexed arguments are `t1` and `t2`; fails the test if there is none.
    function _indexOf(Vm.Log[] memory logs, address emitter, bytes32 topic0, bytes32 t1, bytes32 t2)
        internal
        pure
        returns (uint256)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (log.emitter != emitter || log.topics.length < 3) continue;
            if (log.topics[0] == topic0 && log.topics[1] == t1 && log.topics[2] == t2) return i;
        }
        revert("event not found");
    }

    function _word(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    // ── Constants and chain guard ──────────────────────────────────────────────────────

    function test_Constants() public view {
        assertEq(redeploy.PROPOSALS(), 8);
        assertEq(redeploy.PHASE1_DEPLOYER_GAS(), 6_000_000);
        assertEq(redeploy.EXECUTE_GAS(), 75_000);
        assertEq(redeploy.EXECUTE_GAS(), deployScript.WIRING_EXECUTE_GAS());
    }

    /// @notice The budgets cover what was measured: the phase 1 dry run against Base Sepolia
    /// (2026-12-18) set gas limits summing to 6,632,843 at the 130% multiplier, i.e.
    /// 5,102,187 of forge's own estimate; one execute used up to 53,419 gas on the Base Sepolia
    /// deployment (2026-11-16).
    function test_Budgets_CoverTheMeasuredBaseSepoliaGas() public view {
        assertGe(redeploy.PHASE1_DEPLOYER_GAS(), uint256(6_632_843) * 100 / 130);
        assertGe(redeploy.EXECUTE_GAS(), 53_419);
    }

    function test_RequireChain_AcceptsOnlyTheNamedSupportedChain() public {
        redeploy.requireChain(BASE_SEPOLIA);

        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.WrongChain.selector, 46630, BASE_SEPOLIA));
        redeploy.requireChain(46630);

        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.UnsupportedChain.selector, 1));
        redeploy.requireChain(1);
    }

    // ── resolveMigration ───────────────────────────────────────────────────────────────

    function test_ResolveMigration_ReadsTheSharedContractsFromTheOldSettlement() public view {
        RedeploySettlement.Migration memory m = _live();
        assertEq(address(m.registry), address(d.registry));
        assertEq(address(m.distributor), address(d.distributor));
        assertEq(m.feeToken, address(d.mockUsdt));
        assertEq(address(m.oldSettlement), address(d.settlement));
        assertEq(address(m.oldEscrow), address(d.escrow));
        assertEq(address(m.newSettlement), address(0));
        assertEq(address(m.newEscrow), address(0));
    }

    function test_ResolveMigration_RejectsAddressesWithoutCode() public {
        address nobody = makeAddr("nobody");
        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.NotAContract.selector, "old NiaraSettlement", nobody));
        redeploy.resolveMigration(nobody, address(d.escrow), address(0), address(0));

        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.NotAContract.selector, "old P2PEscrow", nobody));
        redeploy.resolveMigration(address(d.settlement), nobody, address(0), address(0));

        RedeploySettlement.Migration memory m = _phase1();
        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.NotAContract.selector, "new NiaraSettlement", nobody));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), nobody, address(m.newEscrow));

        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.NotAContract.selector, "new P2PEscrow", nobody));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), address(m.newSettlement), nobody);
    }

    /// @dev A NiaraSettlement (admin: this test) and its P2PEscrow on the given contracts.
    function _pair(address distributor, address registry, address feeToken)
        internal
        returns (address settlement, address escrow)
    {
        settlement = address(new NiaraSettlement(address(this), distributor, registry, feeToken, 1 hours));
        escrow = address(new P2PEscrow(address(this), settlement, registry, 1 hours));
    }

    function test_ResolveMigration_RejectsAnOldEscrowOfAnotherSettlement() public {
        (, address otherEscrow) = _pair(address(d.distributor), address(d.registry), address(d.mockUsdt));
        vm.expectRevert(_mismatch("old escrow.settlement"));
        redeploy.resolveMigration(address(d.settlement), otherEscrow, address(0), address(0));
    }

    function test_ResolveMigration_RejectsAnOldSettlementWhoseDistributorHasAnotherRegistry() public {
        ListingRegistry otherRegistry = new ListingRegistry(address(this), address(this), 1 hours);
        CashbackDistributor stray = new CashbackDistributor(address(this), address(otherRegistry), 1 hours, 2_000);
        (address s, address e) = _pair(address(stray), address(d.registry), address(d.mockUsdt));
        vm.expectRevert(_mismatch("distributor.registry"));
        redeploy.resolveMigration(s, e, address(0), address(0));
    }

    function test_ResolveMigration_RejectsTheOldPairAsTheNewOne() public {
        (address s, address e) = _pair(address(d.distributor), address(d.registry), address(d.mockUsdt));
        address old = address(d.settlement);
        address oldEscrow = address(d.escrow);

        vm.expectRevert(_mismatch("new settlement is the old one"));
        redeploy.resolveMigration(old, oldEscrow, old, e);

        vm.expectRevert(_mismatch("new escrow is the old one"));
        redeploy.resolveMigration(old, oldEscrow, s, oldEscrow);
    }

    function test_ResolveMigration_RejectsANewSettlementOnAnotherRegistry() public {
        ListingRegistry otherRegistry = new ListingRegistry(address(this), address(this), 1 hours);
        (address s, address e) = _pair(address(d.distributor), address(otherRegistry), address(d.mockUsdt));
        vm.expectRevert(_mismatch("new settlement.registry"));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), s, e);
    }

    function test_ResolveMigration_RejectsANewSettlementPayingAnotherDistributor() public {
        CashbackDistributor other = new CashbackDistributor(address(this), address(d.registry), 1 hours, 2_000);
        (address s, address e) = _pair(address(other), address(d.registry), address(d.mockUsdt));
        vm.expectRevert(_mismatch("new settlement.distributor"));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), s, e);
    }

    function test_ResolveMigration_RejectsANewSettlementWithAnotherFeeToken() public {
        (address s, address e) = _pair(address(d.distributor), address(d.registry), address(d.mockBrl));
        vm.expectRevert(_mismatch("new settlement.feeToken"));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), s, e);
    }

    function test_ResolveMigration_RejectsANewEscrowOfAnotherNewSettlement() public {
        (address s,) = _pair(address(d.distributor), address(d.registry), address(d.mockUsdt));
        (, address otherEscrow) = _pair(address(d.distributor), address(d.registry), address(d.mockUsdt));
        vm.expectRevert(_mismatch("new escrow.settlement"));
        redeploy.resolveMigration(address(d.settlement), address(d.escrow), s, otherEscrow);
    }

    // ── Phase 1 ────────────────────────────────────────────────────────────────────────

    function test_Phase1_DeploysTheNewPairOnTheSameRegistryDistributorAndFeeToken() public {
        RedeploySettlement.Migration memory m = _phase1();
        NiaraSettlement s = m.newSettlement;
        P2PEscrow e = m.newEscrow;

        assertGt(address(s).code.length, 0);
        assertGt(address(e).code.length, 0);
        assertTrue(address(s) != address(d.settlement));
        assertTrue(address(e) != address(d.escrow));

        assertEq(address(s.listingRegistry()), address(d.registry));
        assertEq(address(s.cashbackDistributor()), address(d.distributor));
        assertEq(s.feeToken(), address(d.mockUsdt));
        assertEq(s.feeBps(), d.settlement.feeBps());
        assertEq(s.timelockDelay(), d.settlement.timelockDelay());
        assertTrue(s.hasRole(ADMIN_ROLE, roles.deployer));

        assertEq(address(e.settlement()), address(s));
        assertEq(address(e.listingRegistry()), address(d.registry));
        assertEq(e.timelockDelay(), d.escrow.timelockDelay());
        assertTrue(e.hasRole(ADMIN_ROLE, roles.deployer));
        assertTrue(e.hasRole(e.TREASURY_ROLE(), roles.deployer));
    }

    /// @notice Phase 1 only proposes: the old pair keeps every role and the new pair has none.
    function test_Phase1_ProposesTheEightActionsAndChangesNothing() public {
        RedeploySettlement.Migration memory m = _phase1();
        uint256 due = block.timestamp + 1 hours;
        address newS = address(m.newSettlement);
        address newE = address(m.newEscrow);

        assertEq(d.distributor.pendingActions(keccak256(abi.encode("GRANT_ROLE", settlementRole, newS))), due);
        assertEq(d.distributor.pendingActions(keccak256(abi.encode("GRANT_ROLE", escrowRole, newE))), due);
        assertEq(m.newSettlement.pendingActions(keccak256(abi.encode("GRANT_ROLE", operatorRole, roles.operator))), due);
        assertEq(d.registry.pendingActions(keccak256(abi.encode("SET_SETTLEMENT", newS))), due);
        assertEq(
            d.distributor.pendingActions(keccak256(abi.encode("REVOKE_ROLE", settlementRole, address(d.settlement)))),
            due
        );
        assertEq(d.distributor.pendingActions(keccak256(abi.encode("REVOKE_ROLE", escrowRole, address(d.escrow)))), due);
        assertEq(d.settlement.pendingActions(keccak256(abi.encode("REVOKE_ROLE", operatorRole, roles.operator))), due);
        assertEq(d.settlement.pendingActions(keccak256(abi.encode("REVOKE_ROLE", ADMIN_ROLE, roles.deployer))), due);
        assertEq(redeploy.executableAt(cfg, m), due);
        assertEq(redeploy.remainingExecutes(cfg, m), 8);

        assertTrue(d.distributor.hasRole(settlementRole, address(d.settlement)));
        assertTrue(d.distributor.hasRole(escrowRole, address(d.escrow)));
        assertTrue(d.settlement.hasRole(operatorRole, roles.operator));
        assertTrue(d.settlement.hasRole(ADMIN_ROLE, roles.deployer));
        assertEq(address(d.registry.settlement()), address(d.settlement));

        assertFalse(d.distributor.hasRole(settlementRole, newS));
        assertFalse(d.distributor.hasRole(escrowRole, newE));
        assertFalse(m.newSettlement.hasRole(operatorRole, roles.operator));
    }

    /// @notice No downtime during the timelock: after phase 1 the old pair still runs the
    /// three demo flows (listing fee, settle, both P2P deals).
    function test_Phase1_TheOldPairKeepsTradingDuringTheTimelock() public {
        _phase1();
        demo.runAll(roles, d);
    }

    function test_Phase1_RevertsWhenTheOperatorDoesNotHoldTheOldRole() public {
        RedeploySettlement.Config memory wrong = cfg;
        wrong.operator = makeAddr("stranger");
        RedeploySettlement.Migration memory m = _live();
        vm.expectRevert(_notReplaceable("operator lacks SETTLEMENT_OPERATOR_ROLE on the old NiaraSettlement"));
        redeploy.deployAndPropose(wrong, m);
    }

    function test_Phase1_RevertsWhenTheDeployerIsNotTheOldAdmin() public {
        RedeploySettlement.Config memory wrong = cfg;
        wrong.deployer = makeAddr("stranger");
        RedeploySettlement.Migration memory m = _live();
        vm.expectRevert(_notReplaceable("deployer is not the old NiaraSettlement's admin"));
        redeploy.deployAndPropose(wrong, m);
    }

    function test_Phase1_RevertsWhenTheOldSettlementLostItsDistributorRole() public {
        _revokeThroughTimelock(d.distributor, settlementRole, address(d.settlement));
        RedeploySettlement.Migration memory live = _live();
        vm.expectRevert(_notReplaceable("old NiaraSettlement lacks SETTLEMENT_ROLE"));
        redeploy.checkReplaceable(cfg, live);
    }

    function test_Phase1_RevertsWhenTheOldEscrowLostItsDistributorRole() public {
        _revokeThroughTimelock(d.distributor, escrowRole, address(d.escrow));
        RedeploySettlement.Migration memory live = _live();
        vm.expectRevert(_notReplaceable("old P2PEscrow lacks ESCROW_ROLE"));
        redeploy.checkReplaceable(cfg, live);
    }

    function test_Phase1_RevertsWhenTheDeployerIsNotTheDistributorAdmin() public {
        vm.prank(roles.deployer);
        d.distributor.renounceRole(ADMIN_ROLE, roles.deployer);
        RedeploySettlement.Migration memory live = _live();
        vm.expectRevert(_notReplaceable("deployer is not the distributor's admin"));
        redeploy.checkReplaceable(cfg, live);
    }

    function test_Phase1_RevertsWhenTheDeployerIsNotTheRegistryAdmin() public {
        vm.prank(roles.deployer);
        d.registry.renounceRole(ADMIN_ROLE, roles.deployer);
        RedeploySettlement.Migration memory live = _live();
        vm.expectRevert(_notReplaceable("deployer is not the registry's admin"));
        redeploy.checkReplaceable(cfg, live);
    }

    function test_Phase1_RevertsWhenTheMigrationAlreadyHasANewPair() public {
        RedeploySettlement.Migration memory m = _phase1();
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.AlreadyRedeployed.selector, address(m.newSettlement)));
        redeploy.deployAndPropose(cfg, m);
    }

    /// @notice A retired pair can never be "replaced" again: the registry links the new one.
    function test_Phase1_RevertsOnAPairThatIsNoLongerLive() public {
        _bothPhases();
        RedeploySettlement.Migration memory retired = _live();
        vm.expectRevert(_notReplaceable("registry is not linked to the old NiaraSettlement"));
        redeploy.deployAndPropose(cfg, retired);
    }

    function test_Phase1_RevertsOnAnUnsupportedChain() public {
        RedeploySettlement.Migration memory m = _live();
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(NiaraScriptBase.UnsupportedChain.selector, 1));
        redeploy.deployAndPropose(cfg, m);
    }

    function test_Phase1_RevertsOnZeroConfigAddresses() public {
        RedeploySettlement.Migration memory m = _live();
        RedeploySettlement.Config memory zero = cfg;
        zero.deployer = address(0);
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.ZeroConfigAddress.selector, "deployer"));
        redeploy.deployAndPropose(zero, m);

        zero = cfg;
        zero.operator = address(0);
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.ZeroConfigAddress.selector, "operator"));
        redeploy.deployAndPropose(zero, m);
    }

    /// @notice The new contract starts at the default fee; if the old one charges another
    /// (changed through its timelock), phase 1 stops instead of deploying a mismatch.
    function test_Phase1_RevertsWhenTheOldFeeIsNotTheDefault() public {
        vm.prank(roles.deployer);
        d.settlement.proposeSetFeeBps(30);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(roles.deployer);
        d.settlement.executeSetFeeBps(30);

        RedeploySettlement.Migration memory m = _live();
        _restoreDeployerNonce();
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.UnexpectedFee.selector, uint16(30), uint16(50)));
        redeploy.deployAndPropose(cfg, m);
    }

    function test_Phase1GasNeeds_IsTheDeployerBudget() public view {
        NiaraScriptBase.GasNeed[] memory needs = redeploy.phase1GasNeeds(cfg);
        assertEq(needs.length, 1);
        assertEq(needs[0].wallet, roles.deployer);
        assertEq(needs[0].gas, redeploy.PHASE1_DEPLOYER_GAS());
        assertEq(needs[0].value, 0);
        assertEq(needs[0].fixedGas, 0);
    }

    function test_Phase1_UsesLessGasThanItsBudget() public {
        RedeploySettlement.Migration memory m = _live();
        _restoreDeployerNonce();
        uint256 before = gasleft();
        redeploy.deployAndPropose(cfg, m);
        assertLt(before - gasleft(), redeploy.PHASE1_DEPLOYER_GAS());
    }

    // ── Phase 2 ────────────────────────────────────────────────────────────────────────

    function test_Phase2_RevertsBeforePhase1() public {
        RedeploySettlement.Migration memory m = _live();
        vm.expectRevert(RedeploySettlement.NotRedeployedYet.selector);
        redeploy.executeOn(cfg, m);
    }

    function test_Phase2_RevertsWhileTheTimelockRuns() public {
        RedeploySettlement.Migration memory m = _phase1();
        uint256 due = redeploy.executableAt(cfg, m);
        vm.warp(due - 1);
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.TimelockStillRunning.selector, due, due - 1));
        redeploy.executeOn(cfg, m);
    }

    function test_Phase2_RetiresTheOldPairAndWiresTheNewOne() public {
        RedeploySettlement.Migration memory m = _bothPhases();

        assertFalse(d.settlement.hasRole(operatorRole, roles.operator));
        assertFalse(d.settlement.hasRole(ADMIN_ROLE, roles.deployer));
        assertFalse(d.distributor.hasRole(settlementRole, address(d.settlement)));
        assertFalse(d.distributor.hasRole(escrowRole, address(d.escrow)));

        assertTrue(d.distributor.hasRole(settlementRole, address(m.newSettlement)));
        assertTrue(d.distributor.hasRole(escrowRole, address(m.newEscrow)));
        assertTrue(m.newSettlement.hasRole(operatorRole, roles.operator));
        assertEq(address(d.registry.settlement()), address(m.newSettlement));

        // Untouched: the registry's own role on the distributor and the old escrow's
        // treasury (to sweep stray tokens).
        assertTrue(d.distributor.hasRole(d.distributor.LISTING_REGISTRY_ROLE(), address(d.registry)));
        assertTrue(d.escrow.hasRole(d.escrow.TREASURY_ROLE(), roles.deployer));

        assertEq(redeploy.remainingExecutes(cfg, m), 0);
        assertEq(redeploy.executableAt(cfg, m), 0);
        redeploy.verifyMigration(cfg, m);
    }

    /// @notice The order that keeps two settlement contracts from ever trading at once: the
    /// old pair loses all three trading roles before the new pair gets any, and the
    /// deployer gives up the old admin only after the registry link moved, as the last step.
    function test_Phase2_NothingNewTradesBeforeEverythingOldStopped() public {
        RedeploySettlement.Migration memory m = _phase1();
        vm.warp(redeploy.executableAt(cfg, m));
        vm.recordLogs();
        redeploy.executeOn(cfg, m);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        address old = address(d.settlement);
        address dist = address(d.distributor);
        // [0..2] the old pair's trading roles, revoked; [3..5] the new pair's, granted;
        // [6] the registry link; [7] the old admin, revoked.
        uint256[8] memory at;
        at[0] = _indexOf(logs, old, ROLE_REVOKED, operatorRole, _word(roles.operator));
        at[1] = _indexOf(logs, dist, ROLE_REVOKED, settlementRole, _word(old));
        at[2] = _indexOf(logs, dist, ROLE_REVOKED, escrowRole, _word(address(d.escrow)));
        at[3] = _indexOf(logs, dist, ROLE_GRANTED, settlementRole, _word(address(m.newSettlement)));
        at[4] = _indexOf(logs, dist, ROLE_GRANTED, escrowRole, _word(address(m.newEscrow)));
        at[5] = _indexOf(logs, address(m.newSettlement), ROLE_GRANTED, operatorRole, _word(roles.operator));
        at[6] = _indexOf(logs, address(d.registry), SETTLEMENT_CHANGED, _word(old), _word(address(m.newSettlement)));
        at[7] = _indexOf(logs, old, ROLE_REVOKED, ADMIN_ROLE, _word(roles.deployer));

        // The operator loses the old role first of all.
        assertLt(at[0], at[1]);
        assertLt(at[0], at[2]);
        // Every old trading role is gone before any new one exists.
        for (uint256 revoked = 0; revoked < 3; revoked++) {
            for (uint256 granted = 3; granted < 6; granted++) {
                assertLt(at[revoked], at[granted]);
            }
        }
        // The old admin goes last, after the whole new wiring.
        for (uint256 i = 0; i < 7; i++) {
            assertLt(at[i], at[7]);
        }
    }

    /// @notice A second run sends nothing (and emits nothing): every step is already done.
    function test_Phase2_CanBeRepeated() public {
        RedeploySettlement.Migration memory m = _bothPhases();
        vm.recordLogs();
        redeploy.executeOn(cfg, m);
        assertEq(vm.getRecordedLogs().length, 0);
        redeploy.verifyMigration(cfg, m);
    }

    /// @notice A run that stopped after the three revocations is finished by running again.
    function test_Phase2_FinishesARunThatStoppedHalfway() public {
        RedeploySettlement.Migration memory m = _phase1();
        vm.warp(redeploy.executableAt(cfg, m));
        vm.startPrank(roles.deployer);
        d.settlement.executeRevokeRole(operatorRole, roles.operator);
        d.distributor.executeRevokeRole(settlementRole, address(d.settlement));
        d.distributor.executeRevokeRole(escrowRole, address(d.escrow));
        vm.stopPrank();
        assertEq(redeploy.remainingExecutes(cfg, m), 5);

        redeploy.executeOn(cfg, m);
        assertEq(redeploy.remainingExecutes(cfg, m), 0);
        redeploy.verifyMigration(cfg, m);
    }

    function test_Phase2GasNeeds_CountsOnlyWhatIsLeft() public {
        RedeploySettlement.Migration memory m = _phase1();
        uint256 executeGas = redeploy.EXECUTE_GAS();
        NiaraScriptBase.GasNeed[] memory needs = redeploy.phase2GasNeeds(cfg, m);
        assertEq(needs.length, 1);
        assertEq(needs[0].wallet, roles.deployer);
        assertEq(needs[0].gas, 8 * executeGas);

        vm.warp(redeploy.executableAt(cfg, m));
        vm.prank(roles.deployer);
        d.settlement.executeRevokeRole(operatorRole, roles.operator);
        assertEq(redeploy.phase2GasNeeds(cfg, m)[0].gas, 7 * executeGas);

        redeploy.executeOn(cfg, m);
        assertEq(redeploy.phase2GasNeeds(cfg, m)[0].gas, 0);
    }

    /// @notice A step whose proposal is gone (here: cancelled) stops phase 2 loudly; it is
    /// never skipped.
    function test_Phase2_RevertsWhenAProposalWasCancelled() public {
        RedeploySettlement.Migration memory m = _phase1();
        bytes32 linkAction = keccak256(abi.encode("SET_SETTLEMENT", address(m.newSettlement)));
        vm.prank(roles.deployer);
        d.registry.cancelAction(linkAction);
        vm.warp(block.timestamp + 1 hours);

        vm.expectRevert(abi.encodeWithSelector(TimelockedAccessControl.ActionNotPending.selector, linkAction));
        redeploy.executeOn(cfg, m);
    }

    /// @notice The new wiring is checked before the old admin is given up: if the old fee
    /// changed during the timelock, phase 2 reverts as a whole (a broadcast would send
    /// nothing, since forge simulates first) and the deployer stays the old admin.
    function test_Phase2_KeepsTheOldAdminUnlessTheNewWiringChecksOut() public {
        RedeploySettlement.Migration memory m = _phase1();
        vm.prank(roles.deployer);
        d.settlement.proposeSetFeeBps(30);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(roles.deployer);
        d.settlement.executeSetFeeBps(30);

        vm.expectRevert(_incomplete("new fee differs from the old one"));
        redeploy.executeOn(cfg, m);
        assertTrue(d.settlement.hasRole(ADMIN_ROLE, roles.deployer));
    }

    // ── After the migration ────────────────────────────────────────────────────────────

    function test_AfterMigration_TheOldSettlementCannotSettle() public {
        _bothPhases();
        vm.prank(roles.operator);
        vm.expectRevert(_unauthorized(roles.operator, operatorRole));
        d.settlement.settle(
            bytes16(uint128(1)),
            address(d.mockBrl),
            address(d.mockUsdt),
            roles.investorA,
            roles.investorB,
            1,
            100,
            uint64(block.timestamp + 1 hours)
        );
    }

    /// @notice Nobody holds the old admin role any more: no role and no parameter of the old
    /// NiaraSettlement can ever change again.
    function test_AfterMigration_NobodyCanReEnableTheOldSettlement() public {
        _bothPhases();
        vm.startPrank(roles.deployer);
        vm.expectRevert(_unauthorized(roles.deployer, ADMIN_ROLE));
        d.settlement.proposeGrantRole(operatorRole, roles.operator);
        vm.expectRevert(_unauthorized(roles.deployer, ADMIN_ROLE));
        d.settlement.proposeSetFeeBps(0);
        vm.stopPrank();
    }

    /// @notice The script can only revoke the operator it knows. Any other holder of
    /// SETTLEMENT_OPERATOR_ROLE on the old contract still cannot settle: every settlement
    /// charges a fee (50 bps, rounded up, never zero), and recording it needs the
    /// SETTLEMENT_ROLE the old contract lost.
    function test_AfterMigration_AnUnknownOldOperatorStillCannotSettle() public {
        address secondOperator = makeAddr("secondOperator");
        _grantThroughTimelock(d.settlement, operatorRole, secondOperator);

        RedeploySettlement.Migration memory m = _bothPhases();
        assertTrue(d.settlement.hasRole(operatorRole, secondOperator));

        // A listed equity, issued through the new pair, with a willing buyer and seller.
        address share = demo.equityFlow(roles, _asDeployment(m)).instrument;
        uint256 amount = 10 ether;
        uint256 price = 1_000e6;
        vm.prank(roles.investorB);
        IERC20(share).approve(address(d.settlement), amount);
        vm.startPrank(roles.investorA);
        d.mockUsdt.mint(roles.investorA, price);
        IERC20(address(d.mockUsdt)).approve(address(d.settlement), price);
        vm.stopPrank();

        vm.prank(secondOperator);
        vm.expectRevert(_unauthorized(address(d.settlement), settlementRole));
        d.settlement.settle(
            bytes16(uint128(7)),
            share,
            address(d.mockUsdt),
            roles.investorA,
            roles.investorB,
            amount,
            price,
            uint64(block.timestamp + 1 hours)
        );
    }

    /// @notice The new pair runs the three demo flows: the listing fee through the moved
    /// registry link, an order-book settlement with a deadline, and both P2P deals.
    function test_AfterMigration_TheNewPairRunsTheThreeDemoFlows() public {
        RedeploySettlement.Migration memory m = _bothPhases();
        NiaraScriptBase.Deployment memory nd = _asDeployment(m);
        uint256 protocolBefore = d.distributor.protocolBalance(address(d.mockUsdt));

        demo.runAll(roles, nd);

        // The same distributor accrued the new pair's fees.
        assertGt(d.distributor.protocolBalance(address(d.mockUsdt)), protocolBefore);
    }

    function test_AfterMigration_TheNewSettlementRejectsAnExpiredMatch() public {
        RedeploySettlement.Migration memory m = _bothPhases();
        address share = demo.equityFlow(roles, _asDeployment(m)).instrument;
        bytes16 matchId = bytes16(uint128(9));
        uint64 deadline = uint64(block.timestamp - 1);

        vm.prank(roles.operator);
        vm.expectRevert(
            abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, matchId, deadline, block.timestamp)
        );
        m.newSettlement.settle(
            matchId, share, address(d.mockUsdt), roles.investorA, roles.investorB, 1 ether, 100e6, deadline
        );
    }

    /// @notice A deal still open in the old escrow when the migration runs can no longer be
    /// accepted, but its proposer can cancel it and anyone can expire it: both refunds work.
    function test_AfterMigration_AnOldEscrowDealCanOnlyBeRefunded() public {
        address bond = demo.fixedIncomeFlow(roles, d).instrument;
        bytes32 cancelled = _openOldDeal(bond, 1);
        bytes32 expired = _openOldDeal(bond, 2);
        uint256 heldBefore = IERC20(bond).balanceOf(roles.investorA);

        _bothPhases();

        vm.startPrank(roles.investorB);
        d.mockUsdt.mint(roles.investorB, 100e6);
        IERC20(address(d.mockUsdt)).approve(address(d.escrow), 100e6);
        vm.expectRevert(_unauthorized(address(d.escrow), escrowRole));
        d.escrow.acceptDeal(cancelled);
        vm.stopPrank();

        vm.prank(roles.investorA);
        d.escrow.cancelDeal(cancelled);
        vm.warp(block.timestamp + 7 days);
        d.escrow.expireDeal(expired);

        assertEq(IERC20(bond).balanceOf(roles.investorA), heldBefore + 2 ether);
        assertEq(d.escrow.totalEscrowed(bond), 0);
    }

    /// @notice The old escrow's `openDeal` cannot be switched off. A deal opened there after
    /// the migration can never execute, and its deposit can always be taken back.
    function test_AfterMigration_AnOldEscrowDealOpenedLateCanOnlyBeRefunded() public {
        address bond = demo.fixedIncomeFlow(roles, d).instrument;
        _bothPhases();
        uint256 heldBefore = IERC20(bond).balanceOf(roles.investorA);

        bytes32 late = _openOldDeal(bond, 3);
        vm.startPrank(roles.investorB);
        d.mockUsdt.mint(roles.investorB, 100e6);
        IERC20(address(d.mockUsdt)).approve(address(d.escrow), 100e6);
        vm.expectRevert(_unauthorized(address(d.escrow), escrowRole));
        d.escrow.acceptDeal(late);
        vm.stopPrank();

        vm.prank(roles.investorA);
        d.escrow.cancelDeal(late);
        assertEq(IERC20(bond).balanceOf(roles.investorA), heldBefore);
        assertEq(d.escrow.totalEscrowed(bond), 0);
    }

    /// @notice The old escrow keeps its treasury, so tokens sent to it by mistake can still
    /// be swept.
    function test_AfterMigration_TheOldEscrowCanStillSweepStrayTokens() public {
        _bothPhases();
        address treasury = makeAddr("treasury");
        d.mockUsdt.mint(address(d.escrow), 5e6);
        vm.prank(roles.deployer);
        d.escrow.sweepExcess(address(d.mockUsdt), treasury);
        assertEq(IERC20(address(d.mockUsdt)).balanceOf(treasury), 5e6);
    }

    /// @dev Investor A opens a deal in the OLD escrow selling 1 bond to investor B for
    /// 100 mock USDT, open for 7 days.
    function _openOldDeal(address bond, uint128 id) internal returns (bytes32 dealKey) {
        P2PEscrow.DealTerms memory terms = P2PEscrow.DealTerms({
            counterparty: roles.investorB,
            assetToken: bond,
            paymentToken: address(d.mockUsdt),
            proposerSide: P2PEscrow.DealSide.Sell,
            assetAmount: 1 ether,
            paymentAmount: 100e6
        });
        vm.startPrank(roles.investorA);
        IERC20(bond).approve(address(d.escrow), 1 ether);
        dealKey = d.escrow.openDeal(bytes16(id), terms, uint64(block.timestamp + 7 days));
        vm.stopPrank();
    }

    // ── verifyMigration ────────────────────────────────────────────────────────────────

    function test_VerifyMigration_NamesTheFirstGap() public {
        RedeploySettlement.Migration memory live = _live();
        vm.expectRevert(RedeploySettlement.NotRedeployedYet.selector);
        redeploy.verifyMigration(cfg, live);

        RedeploySettlement.Migration memory m = _phase1();
        vm.expectRevert(_incomplete("SETTLEMENT_ROLE -> new NiaraSettlement"));
        redeploy.verifyMigration(cfg, m);

        vm.warp(redeploy.executableAt(cfg, m));
        vm.startPrank(roles.deployer);
        d.distributor.executeGrantRole(settlementRole, address(m.newSettlement));
        vm.stopPrank();
        vm.expectRevert(_incomplete("ESCROW_ROLE -> new P2PEscrow"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.distributor.executeGrantRole(escrowRole, address(m.newEscrow));
        vm.expectRevert(_incomplete("SETTLEMENT_OPERATOR_ROLE -> operator on the new NiaraSettlement"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        m.newSettlement.executeGrantRole(operatorRole, roles.operator);
        vm.expectRevert(_incomplete("ListingRegistry.settlement -> new NiaraSettlement"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.registry.executeSetSettlement(address(m.newSettlement));
        vm.expectRevert(_incomplete("old NiaraSettlement still holds SETTLEMENT_ROLE"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.distributor.executeRevokeRole(settlementRole, address(d.settlement));
        vm.expectRevert(_incomplete("old P2PEscrow still holds ESCROW_ROLE"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.distributor.executeRevokeRole(escrowRole, address(d.escrow));
        vm.expectRevert(_incomplete("operator still holds SETTLEMENT_OPERATOR_ROLE on the old NiaraSettlement"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.settlement.executeRevokeRole(operatorRole, roles.operator);
        vm.expectRevert(_incomplete("deployer is still the old NiaraSettlement's admin"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        d.settlement.executeRevokeRole(ADMIN_ROLE, roles.deployer);
        redeploy.verifyMigration(cfg, m);
    }

    /// @notice The admin checks on the new pair: an admin that renounced is reported.
    function test_VerifyMigration_ChecksTheNewPairsAdmin() public {
        RedeploySettlement.Migration memory m = _bothPhases();
        vm.prank(roles.deployer);
        m.newEscrow.renounceRole(ADMIN_ROLE, roles.deployer);
        vm.expectRevert(_incomplete("deployer is not the new P2PEscrow's admin"));
        redeploy.verifyMigration(cfg, m);

        vm.prank(roles.deployer);
        m.newSettlement.renounceRole(ADMIN_ROLE, roles.deployer);
        vm.expectRevert(_incomplete("deployer is not the new NiaraSettlement's admin"));
        redeploy.verifyMigration(cfg, m);
    }

    // ── Entry points (environment) and the rehearsal ───────────────────────────────────

    /// @notice The environment path, in ONE test: `vm.setEnv` changes the whole process, so
    /// this test uses HyperEVM testnet's variables (`*_998`, which no other test writes) and
    /// the same DEPLOYER_ADDRESS / OPERATOR_ADDRESS values LocalSimulationTest writes.
    function test_EntryPoints_ReadTheEnvironmentOfTheCurrentChain() public {
        vm.chainId(HYPEREVM_TESTNET);
        DemoNiaraFlows.Roles memory anvil = new LocalSimulation().anvilRoles();
        NiaraScriptBase.Deployment memory live = _deployOnTheCurrentChain(anvil);

        vm.setEnv("DEPLOYER_ADDRESS", vm.toString(anvil.deployer));
        vm.setEnv("OPERATOR_ADDRESS", vm.toString(anvil.operator));
        vm.setEnv("DEPLOYED_SETTLEMENT_ADDRESS_998", vm.toString(address(live.settlement)));
        vm.setEnv("DEPLOYED_ESCROW_ADDRESS_998", vm.toString(address(live.escrow)));
        vm.setEnv("REDEPLOYED_SETTLEMENT_ADDRESS_998", "");
        vm.setEnv("REDEPLOYED_ESCROW_ADDRESS_998", "");

        RedeploySettlement.Config memory read = redeploy.readConfig();
        assertEq(read.deployer, anvil.deployer);
        assertEq(read.operator, anvil.operator);
        RedeploySettlement.Migration memory m = redeploy.readLiveMigration();
        assertEq(address(m.oldSettlement), address(live.settlement));
        assertEq(address(m.oldEscrow), address(live.escrow));

        _rehearseAndRollBack(live, anvil.deployer);
        _runTheEntryPoints(read);

        vm.setEnv("REDEPLOYED_SETTLEMENT_ADDRESS_998", "");
        vm.setEnv("REDEPLOYED_ESCROW_ADDRESS_998", "");
        vm.setEnv("DEPLOYED_SETTLEMENT_ADDRESS_998", "");
        vm.setEnv("DEPLOYED_ESCROW_ADDRESS_998", "");
    }

    /// @dev Both deploy phases on the current chain, with the given roles.
    function _deployOnTheCurrentChain(DemoNiaraFlows.Roles memory who)
        internal
        returns (NiaraScriptBase.Deployment memory live)
    {
        DeployNiara.Config memory deployCfg = DeployNiara.Config({
            deployer: who.deployer,
            listingAuthority: who.listingAuthority,
            operator: who.operator,
            timelockDelay: 1 hours,
            cashbackBps: 2_000
        });
        live = deployScript.deployAndPropose(deployCfg);
        vm.warp(block.timestamp + 1 hours);
        deployScript.executeWiringOn(deployCfg, live);
    }

    /// @dev The rehearsal reads the same variables as the entry points and runs both phases
    /// in one execution; its effects are rolled back so the entry points start from the live
    /// pair.
    function _rehearseAndRollBack(NiaraScriptBase.Deployment memory live, address deployer) internal {
        uint256 snapshot = vm.snapshotState();
        RedeploySettlement.Migration memory rehearsed = new RedeploySettlementRehearsal().run(HYPEREVM_TESTNET);
        assertEq(address(live.registry.settlement()), address(rehearsed.newSettlement));
        assertFalse(live.settlement.hasRole(ADMIN_ROLE, deployer));
        assertEq(redeploy.remainingExecutes(redeploy.readConfig(), rehearsed), 0);
        vm.revertToState(snapshot);
        assertEq(address(live.registry.settlement()), address(live.settlement));
    }

    /// @dev Phase 1, the timelock, phase 2 and the check, through the entry points.
    function _runTheEntryPoints(RedeploySettlement.Config memory read) internal {
        bytes memory wrongChain =
            abi.encodeWithSelector(RedeploySettlement.WrongChain.selector, BASE_SEPOLIA, HYPEREVM_TESTNET);
        vm.expectRevert(wrongChain);
        redeploy.run(BASE_SEPOLIA);

        RedeploySettlement.Migration memory m = redeploy.run(HYPEREVM_TESTNET);
        vm.setEnv("REDEPLOYED_SETTLEMENT_ADDRESS_998", vm.toString(address(m.newSettlement)));
        vm.setEnv("REDEPLOYED_ESCROW_ADDRESS_998", vm.toString(address(m.newEscrow)));

        // Phase 1 refuses to run twice once the new pair is recorded.
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.AlreadyRedeployed.selector, address(m.newSettlement)));
        redeploy.run(HYPEREVM_TESTNET);

        RedeploySettlement.Migration memory both = redeploy.readMigration();
        assertEq(address(both.newSettlement), address(m.newSettlement));
        assertEq(address(both.newEscrow), address(m.newEscrow));

        uint256 due = redeploy.executableAt(read, both);
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.TimelockStillRunning.selector, due, block.timestamp));
        redeploy.executeRedeploy(HYPEREVM_TESTNET);
        vm.expectRevert(_incomplete("SETTLEMENT_ROLE -> new NiaraSettlement"));
        redeploy.verify(HYPEREVM_TESTNET);

        vm.warp(due);
        vm.expectRevert(wrongChain);
        redeploy.executeRedeploy(BASE_SEPOLIA);
        redeploy.executeRedeploy(HYPEREVM_TESTNET);
        redeploy.verify(HYPEREVM_TESTNET);
        vm.expectRevert(wrongChain);
        redeploy.verify(BASE_SEPOLIA);
    }

    /// @notice The rehearsal checks the chain it is given before reading anything else.
    function test_Rehearsal_RefusesTheWrongChain() public {
        RedeploySettlementRehearsal rehearsal = new RedeploySettlementRehearsal();
        vm.expectRevert(abi.encodeWithSelector(RedeploySettlement.WrongChain.selector, 46630, BASE_SEPOLIA));
        rehearsal.run(46630);
    }
}
