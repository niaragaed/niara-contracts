// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {RedeploySettlement} from "../../script/RedeploySettlement.s.sol";
import {NiaraSettlement} from "../../src/NiaraSettlement.sol";
import {P2PEscrow} from "../../src/P2PEscrow.sol";

/// @dev `settle` as the NiaraSettlement deployed in November 2026 has it: built before the
/// settlement deadline (commit 1f433db), it takes no `deadline`.
interface ILegacySettlement {
    function settle(
        bytes16 matchId,
        address assetToken,
        address paymentToken,
        address buyer,
        address seller,
        uint256 assetAmount,
        uint256 paymentAmount
    ) external returns (uint256 feeCharged);
}

/// @notice Both phases of `script/RedeploySettlement.s.sol` against the REAL state of a v1
/// deployment, on a local fork: nothing is sent to the chain. One concrete contract per chain
/// (`RedeploySettlementBaseSepolia.t.sol`, `RedeploySettlementRobinhood.t.sol`,
/// `RedeploySettlementTempo.t.sol`), each skipped unless the fork is its chain, so a plain
/// `forge test` never touches the network.
///
/// The v1 deployment has the same addresses on Base Sepolia, Robinhood Chain testnet and Tempo
/// testnet: the same deployer created every contract from the same nonces, and the demo used
/// the same wallets (README, "v1 deployments").
abstract contract RedeploySettlementForkBase is Test {
    address internal constant DEPLOYER = 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3;
    address internal constant OPERATOR = 0x59ff48062E4BfAb0F0DD94377b0C6f8203f078f3;
    address internal constant OLD_SETTLEMENT = 0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F;
    address internal constant OLD_ESCROW = 0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361;
    address internal constant REGISTRY = 0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f;
    address internal constant DISTRIBUTOR = 0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4;
    address internal constant MOCK_USDT = 0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457;
    address internal constant T_EQTY = 0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7;
    address internal constant T_BOND = 0x4b6999CF049b05e23202e85bdF936edeBe77B5b2;
    address internal constant INVESTOR_A = 0x20fFBc64D8b8941003e0B10e07a4e0BfAcEcAE85;
    address internal constant INVESTOR_B = 0xEda1A2ED4B76c8F0EE471B4DB750CAdBf6Fd9E06;

    /// @dev topic0 the engine filters settlements by (evm-adapter.ts, `SETTLED_TOPIC`).
    bytes32 internal constant SETTLED_TOPIC =
        keccak256("Settled(bytes16,address,address,address,address,uint256,uint256,uint256)");

    RedeploySettlement internal redeploy;
    RedeploySettlement.Config internal cfg;

    /// @dev The chain id the fork must have for this contract's tests to run.
    function forkChainId() internal pure virtual returns (uint256);

    function _skipUnlessFork() internal returns (bool skipped) {
        if (block.chainid != forkChainId()) {
            vm.skip(true);
            return true;
        }
        redeploy = new RedeploySettlement();
        cfg = RedeploySettlement.Config({deployer: DEPLOYER, operator: OPERATOR});
    }

    function _migrate() internal returns (RedeploySettlement.Migration memory m) {
        m = redeploy.resolveMigration(OLD_SETTLEMENT, OLD_ESCROW, address(0), address(0));
        uint64 nonce = vm.getNonce(DEPLOYER);
        m = redeploy.deployAndPropose(cfg, m);
        // The addresses phase 1 will have if the deployer sends nothing else first.
        assertEq(address(m.newSettlement), vm.computeCreateAddress(DEPLOYER, nonce));
        assertEq(address(m.newEscrow), vm.computeCreateAddress(DEPLOYER, nonce + 1));
        console2.log("Chain id:", block.chainid, "| fork block:", block.number);
        console2.log("Deployer nonce before phase 1:", nonce);
        console2.log("Timelock delay (s):", m.oldSettlement.timelockDelay());
        console2.log("New NiaraSettlement:", address(m.newSettlement));
        console2.log("New P2PEscrow:      ", address(m.newEscrow));

        uint256 executableAt = redeploy.executableAt(cfg, m);
        console2.log("Phase 2 executable at:", executableAt, "| phase 1 at:", block.timestamp);
        vm.warp(executableAt);
        redeploy.executeOn(cfg, m);
    }

    /// @notice The live pair is the one the script expects to replace.
    function test_Fork_TheLivePairIsReplaceable() public {
        if (_skipUnlessFork()) return;
        RedeploySettlement.Migration memory m =
            redeploy.resolveMigration(OLD_SETTLEMENT, OLD_ESCROW, address(0), address(0));
        assertEq(address(m.registry), REGISTRY);
        assertEq(address(m.distributor), DISTRIBUTOR);
        assertEq(m.feeToken, MOCK_USDT);
        redeploy.checkReplaceable(cfg, m);
    }

    /// @notice After both phases the old NiaraSettlement can no longer settle and its admin
    /// is gone, while the new one settles a real listed equity with a deadline, emits the
    /// `Settled` event the engine already filters, and refuses an expired match.
    function test_Fork_TheNewSettlementSettlesAndTheOldOneCannot() public {
        if (_skipUnlessFork()) return;
        RedeploySettlement.Migration memory m = _migrate();
        redeploy.verifyMigration(cfg, m);
        assertEq(redeploy.remainingExecutes(cfg, m), 0);

        // The old contract, through its own (deadline-less) ABI: the operator lost its role.
        bytes32 operatorRole = m.oldSettlement.SETTLEMENT_OPERATOR_ROLE();
        vm.prank(OPERATOR);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, OPERATOR, operatorRole)
        );
        ILegacySettlement(OLD_SETTLEMENT).settle(bytes16(uint128(1)), T_EQTY, MOCK_USDT, INVESTOR_A, INVESTOR_B, 1 ether, 25e6);
        assertFalse(m.oldSettlement.hasRole(0x00, DEPLOYER));

        // The new ABI does not exist on the old contract: a call shaped for the new one can
        // never land there by mistake.
        uint64 deadline = uint64(block.timestamp + 1 hours);
        vm.prank(OPERATOR);
        (bool ok, bytes memory data) = OLD_SETTLEMENT.call(
            abi.encodeCall(
                NiaraSettlement.settle,
                (bytes16(uint128(1)), T_EQTY, MOCK_USDT, INVESTOR_A, INVESTOR_B, 1 ether, 25e6, deadline)
            )
        );
        assertFalse(ok);
        assertEq(data.length, 0);

        // Investor B sells 1 tEQTY to investor A for 25 mock USDT on the new contract.
        vm.prank(INVESTOR_B);
        IERC20(T_EQTY).approve(address(m.newSettlement), 1 ether);
        vm.prank(INVESTOR_A);
        IERC20(MOCK_USDT).approve(address(m.newSettlement), 25e6);
        uint256 sellerUsdt = IERC20(MOCK_USDT).balanceOf(INVESTOR_B);
        uint256 buyerShares = IERC20(T_EQTY).balanceOf(INVESTOR_A);

        bytes16 matchId = bytes16(keccak256("niara-fork-redeploy-match"));
        vm.recordLogs();
        vm.prank(OPERATOR);
        uint256 fee = m.newSettlement.settle(matchId, T_EQTY, MOCK_USDT, INVESTOR_A, INVESTOR_B, 1 ether, 25e6, deadline);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(fee, 125_000); // ceil(25e6 * 50 / 10_000)
        assertEq(IERC20(T_EQTY).balanceOf(INVESTOR_A), buyerShares + 1 ether);
        assertEq(IERC20(MOCK_USDT).balanceOf(INVESTOR_B), sellerUsdt + 25e6 - fee);
        assertTrue(m.newSettlement.settledMatches(matchId));
        bool settledSeen;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(m.newSettlement) && logs[i].topics[0] == SETTLED_TOPIC) settledSeen = true;
        }
        assertTrue(settledSeen);

        bytes16 lateId = bytes16(keccak256("niara-fork-redeploy-late-match"));
        uint64 past = uint64(block.timestamp - 1);
        vm.prank(OPERATOR);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, lateId, past, block.timestamp));
        m.newSettlement.settle(lateId, T_EQTY, MOCK_USDT, INVESTOR_A, INVESTOR_B, 1 ether, 25e6, past);
    }

    /// @notice A P2P deal runs on the new escrow, and the old escrow can no longer execute
    /// one (a deal opened there can only be refunded).
    function test_Fork_P2PMovesToTheNewEscrow() public {
        if (_skipUnlessFork()) return;
        RedeploySettlement.Migration memory m = _migrate();

        P2PEscrow.DealTerms memory terms = P2PEscrow.DealTerms({
            counterparty: INVESTOR_B,
            assetToken: T_BOND,
            paymentToken: MOCK_USDT,
            proposerSide: P2PEscrow.DealSide.Sell,
            assetAmount: 1 ether,
            paymentAmount: 10e6
        });
        uint64 expiresAt = uint64(block.timestamp + 1 days);

        vm.startPrank(INVESTOR_A);
        IERC20(T_BOND).approve(address(m.newEscrow), 1 ether);
        bytes32 dealKey = m.newEscrow.openDeal(bytes16(keccak256("niara-fork-new-deal")), terms, expiresAt);
        IERC20(T_BOND).approve(OLD_ESCROW, 1 ether);
        bytes32 oldKey = m.oldEscrow.openDeal(bytes16(keccak256("niara-fork-old-deal")), terms, expiresAt);
        vm.stopPrank();

        vm.startPrank(INVESTOR_B);
        IERC20(MOCK_USDT).approve(address(m.newEscrow), 10e6);
        m.newEscrow.acceptDeal(dealKey);
        IERC20(MOCK_USDT).approve(OLD_ESCROW, 10e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, OLD_ESCROW, m.distributor.ESCROW_ROLE()
            )
        );
        m.oldEscrow.acceptDeal(oldKey);
        vm.stopPrank();
        assertTrue(m.newEscrow.getDeal(dealKey).status == P2PEscrow.DealStatus.Executed);

        vm.prank(INVESTOR_A);
        m.oldEscrow.cancelDeal(oldKey);
        assertEq(m.oldEscrow.totalEscrowed(T_BOND), 0);
    }
}
