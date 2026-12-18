// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {DeployNiara} from "../../script/Deploy.s.sol";
import {DemoNiaraFlows} from "../../script/Demo.s.sol";
import {NiaraScriptBase} from "../../script/NiaraScriptBase.sol";
import {IListingRegistry} from "../../src/interfaces/IListingRegistry.sol";

/// @notice The v1 deployment planned for HyperEVM testnet (998), rehearsed on a local fork of
/// its real state. Nothing is sent to the chain. The rehearsal runs deploy phase 1 from the
/// real deployer at its real nonce, the timelock wait, deploy phase 2, then the three demo
/// flows with the real role wallets:
///
///   forge test --match-path test/fork/HyperEVMDeployPlan.t.sol --fork-url hyperevm_testnet --disable-block-gas-limit -vv
///
/// Why `--disable-block-gas-limit`: the fork's latest block is a small block (3,000,000 gas),
/// and forge 1.11.0 caps every broadcast call at that limit. ListingRegistry needs about 4.05M
/// gas, so without the flag the rehearsal fails inside forge. On the chain, the deployer sends
/// phase 1 in big blocks (README, "HyperEVM testnet: full deployment plan").
///
/// Skipped unless the fork is HyperEVM testnet, so a plain `forge test` never reaches the
/// network.
contract HyperEVMDeployPlanForkTest is Test {
    uint256 internal constant HYPEREVM_TESTNET = 998;

    // The role wallets of the v1 deployments (README, "v1 deployments").
    address internal constant DEPLOYER = 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3;
    address internal constant LISTING_AUTHORITY = 0x488dA5CDD3cB6A32C37c3d310a252520da493FAa;
    address internal constant OPERATOR = 0x59ff48062E4BfAb0F0DD94377b0C6f8203f078f3;
    address internal constant ISSUER = 0x0879208C78c34e1FC22E39d5fC94C0C3507f6dAD;
    address internal constant INVESTOR_A = 0x20fFBc64D8b8941003e0B10e07a4e0BfAcEcAE85;
    address internal constant INVESTOR_B = 0xEda1A2ED4B76c8F0EE471B4DB750CAdBf6Fd9E06;

    /// @dev `DEMO_GAS_FUNDING_WEI_998` (README, "HyperEVM top-up").
    uint256 internal constant DEMO_GAS_FUNDING = 975_000_000_000_000;

    DeployNiara internal deploy;
    DemoNiaraFlows internal demo;
    DeployNiara.Config internal cfg;
    DemoNiaraFlows.Roles internal roles;

    function _skipUnlessHyperEvmFork() internal returns (bool skipped) {
        if (block.chainid != HYPEREVM_TESTNET) {
            vm.skip(true);
            return true;
        }
        deploy = new DeployNiara();
        demo = new DemoNiaraFlows();
        cfg = DeployNiara.Config({
            deployer: DEPLOYER,
            listingAuthority: LISTING_AUTHORITY,
            operator: OPERATOR,
            timelockDelay: deploy.DEFAULT_TIMELOCK_DELAY(),
            cashbackBps: deploy.DEFAULT_CASHBACK_BPS()
        });
        roles = DemoNiaraFlows.Roles({
            deployer: DEPLOYER,
            listingAuthority: LISTING_AUTHORITY,
            operator: OPERATOR,
            issuer: ISSUER,
            investorA: INVESTOR_A,
            investorB: INVESTOR_B
        });
    }

    /// @dev Both deploy phases, checking that phase 1 puts every contract at the address the
    /// deployer's nonce gives.
    function _deployBothPhases() internal returns (NiaraScriptBase.Deployment memory d) {
        uint64 nonce = vm.getNonce(DEPLOYER);
        d = deploy.deployAndPropose(cfg);

        assertEq(address(d.mockUsdt), vm.computeCreateAddress(DEPLOYER, nonce));
        assertEq(address(d.mockBrl), vm.computeCreateAddress(DEPLOYER, nonce + 1));
        assertEq(address(d.registry), vm.computeCreateAddress(DEPLOYER, nonce + 2));
        assertEq(address(d.factory), vm.computeCreateAddress(address(d.registry), 1));
        assertEq(address(d.distributor), vm.computeCreateAddress(DEPLOYER, nonce + 3));
        assertEq(address(d.settlement), vm.computeCreateAddress(DEPLOYER, nonce + 4));
        assertEq(address(d.escrow), vm.computeCreateAddress(DEPLOYER, nonce + 5));
        assertEq(vm.getNonce(DEPLOYER), nonce + 11); // six creations and five proposals

        console2.log("Chain id:", block.chainid, "| fork block:", block.number);
        console2.log("Deployer nonce before phase 1:", nonce);
        console2.log("Mock USDT:          ", address(d.mockUsdt));
        console2.log("Mock BRL:           ", address(d.mockBrl));
        console2.log("ListingRegistry:    ", address(d.registry));
        console2.log("AssetTokenFactory:  ", address(d.factory));
        console2.log("CashbackDistributor:", address(d.distributor));
        console2.log("NiaraSettlement:    ", address(d.settlement));
        console2.log("P2PEscrow:          ", address(d.escrow));

        uint256 executeAfter = deploy.wiringExecutableAt(cfg, d);
        console2.log("Phase 2 executable at:", executeAfter, "| phase 1 at:", block.timestamp);
        assertEq(executeAfter, block.timestamp + cfg.timelockDelay);
        vm.warp(executeAfter);
        deploy.executeWiringOn(cfg, d);
    }

    /// @dev Logs what each signing wallet must hold for `phase` at forge's max fee (twice the
    /// base fee plus 1 wei), and returns what the deployer needs.
    function _logNeeds(string memory phase, NiaraScriptBase.GasNeed[] memory needs)
        internal
        view
        returns (uint256 deployerNeeds)
    {
        uint256 feePerGas = 2 * block.basefee + 1;
        console2.log(phase);
        for (uint256 i = 0; i < needs.length; i++) {
            (uint256 required, uint256 available,) = deploy.gasShortfall(needs[i], feePerGas);
            if (required == 0) continue;
            console2.log(string.concat("  ", needs[i].role, " needs (wei):"), required, "| holds now:", available);
            if (needs[i].wallet == DEPLOYER) deployerNeeds += required;
        }
    }

    /// @notice Phase 1 creates the six contracts at the addresses the deployer's nonce gives.
    /// After the timelock, phase 2 leaves exactly the wiring `verifyWiring` checks: the four
    /// roles, the registry's settlement link, both mock currencies Approved, fee 50 bps and
    /// cashback 2000 bps. Also logs each phase's funding at the chain's current base fee.
    function test_Fork_FullDeploymentAndWiring() public {
        if (_skipUnlessHyperEvmFork()) return;
        uint256 deployerTotal = _logNeeds("== Phase 1 ==", deploy.phase1GasNeeds(cfg));

        // Phase 1 has to exist before phase 2's needs can be read; the needs only depend on
        // what is still to send.
        uint64 nonce = vm.getNonce(DEPLOYER);
        NiaraScriptBase.Deployment memory d = deploy.deployAndPropose(cfg);
        assertEq(vm.getNonce(DEPLOYER), nonce + 11);
        deployerTotal += _logNeeds("== Phase 2 ==", deploy.phase2GasNeeds(cfg, d));
        deployerTotal += _logNeeds(
            "== Demo (top-up and three flows) ==", demo.demoGasNeeds(roles, true, true, true, DEMO_GAS_FUNDING)
        );
        console2.log("Deployer, all three at their maximum (wei):", deployerTotal, "| holds:", DEPLOYER.balance);

        vm.warp(deploy.wiringExecutableAt(cfg, d));
        deploy.executeWiringOn(cfg, d);
        deploy.verifyWiring(cfg, d);
        assertEq(address(d.registry.settlement()), address(d.settlement));
        assertEq(d.settlement.feeToken(), address(d.mockUsdt));
    }

    /// @notice The rest of the stack the engine needs on 998: after both phases, the demo
    /// runs its three flows. They list tEQTY (Equity, order book) and tBOND (FixedIncome, P2P),
    /// settle one equity trade through NiaraSettlement, and run one tBOND deal and one mock BRL
    /// deal through P2PEscrow. Each flow checks its own balances and reverts if any is wrong.
    function test_Fork_DemoListsTheInstrumentsTheEngineNeeds() public {
        if (_skipUnlessHyperEvmFork()) return;
        NiaraScriptBase.Deployment memory d = _deployBothPhases();

        demo.fundGas(roles, DEMO_GAS_FUNDING);
        DemoNiaraFlows.Outcome memory equity = demo.equityFlow(roles, d);
        DemoNiaraFlows.Outcome memory fixedIncome = demo.fixedIncomeFlow(roles, d);
        demo.currencyFlow(roles, d);

        IListingRegistry.Listing memory eq = d.registry.getListing(equity.instrument);
        IListingRegistry.Listing memory fi = d.registry.getListing(fixedIncome.instrument);
        assertEq(uint8(eq.status), uint8(IListingRegistry.ListingStatus.Approved));
        assertEq(uint8(eq.assetClass), uint8(IListingRegistry.AssetClass.Equity));
        assertEq(eq.issuer, ISSUER);
        assertEq(uint8(fi.status), uint8(IListingRegistry.ListingStatus.Approved));
        assertEq(uint8(fi.assetClass), uint8(IListingRegistry.AssetClass.FixedIncome));
        assertEq(fi.issuer, ISSUER);
        // Both instruments come from the factory, at its nonces 1 and 2.
        assertEq(equity.instrument, vm.computeCreateAddress(address(d.factory), 1));
        assertEq(fixedIncome.instrument, vm.computeCreateAddress(address(d.factory), 2));

        console2.log("tEQTY (Equity):     ", equity.instrument);
        console2.log("tBOND (FixedIncome):", fixedIncome.instrument);
        console2.log("Equity fee charged (mock USDT base units):", equity.fee);
    }
}
