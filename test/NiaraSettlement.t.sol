// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Test.sol";
import {ListingFeeHelpers} from "./helpers/ListingFeeHelpers.sol";
import {NiaraSettlement} from "../src/NiaraSettlement.sol";
import {CashbackDistributor} from "../src/CashbackDistributor.sol";
import {AssetToken} from "../src/AssetToken.sol";
import {ListingRegistry} from "../src/ListingRegistry.sol";
import {AssetTokenFactory} from "../src/AssetTokenFactory.sol";
import {NativeAssetToken} from "../src/NativeAssetToken.sol";
import {IListingRegistry} from "../src/interfaces/IListingRegistry.sol";
import {TimelockedAccessControl} from "../src/governance/TimelockedAccessControl.sol";
import {MockBackingGateway} from "./mocks/MockBackingGateway.sol";
import {MockFeeOnTransferToken} from "./mocks/MockFeeOnTransferToken.sol";
import {MockUSDT} from "./mocks/MockUSDT.sol";
import {MockWBTC} from "./mocks/MockWBTC.sol";
import {MaliciousReentrantToken} from "./mocks/MaliciousReentrantToken.sol";
import {MaliciousHookToken} from "./mocks/MaliciousHookToken.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract NiaraSettlementTest is ListingFeeHelpers {
    NiaraSettlement public settlement;
    CashbackDistributor public distributor;
    ListingRegistry public registry;
    NativeAssetToken public assetToken;
    MockUSDT public usdt;
    MockWBTC public wbtc;

    address public admin = makeAddr("admin");
    address public listingAuthority = makeAddr("listingAuthority");
    address public issuer = makeAddr("issuer");
    address public operator = makeAddr("operator");
    address public buyer = makeAddr("buyer");
    address public seller = makeAddr("seller");

    uint256 public constant TIMELOCK_DELAY = 2 days;
    bytes32 public constant DOC_HASH = keccak256("acme-offering-document");

    bytes32 public settlementOperatorRole;

    /// @dev Match id used by re-entrant calls armed in hostile tokens.
    bytes16 internal constant REENTRANT_MATCH_ID = bytes16(keccak256("reentrant-match"));
    uint128 internal matchCounter;
    bytes32 public settlementRoleOnDistributor;

    function setUp() public {
        registry = new ListingRegistry(admin, listingAuthority, TIMELOCK_DELAY);
        distributor = new CashbackDistributor(admin, address(registry), TIMELOCK_DELAY, 1_000);
        usdt = new MockUSDT();
        wbtc = new MockWBTC();
        settlement =
            new NiaraSettlement(admin, address(distributor), address(registry), address(usdt), TIMELOCK_DELAY);

        settlementOperatorRole = settlement.SETTLEMENT_OPERATOR_ROLE();
        settlementRoleOnDistributor = distributor.SETTLEMENT_ROLE();

        _distributorGrantRole(settlementRoleOnDistributor, address(settlement));
        _settlementGrantRole(settlementOperatorRole, operator);
        _wireListingFee(registry, distributor, address(settlement), admin);

        // Native Equity instrument: issued by the issuer, listed, approved, and a 1,000-unit
        // batch issued to the seller through the registry.
        assetToken = _issueListedNative(IListingRegistry.AssetClass.Equity, seller, 1_000 ether);

        _listCurrency(address(usdt));
        _listCurrency(address(wbtc));
        usdt.mint(buyer, 1_000_000e6);
        wbtc.mint(buyer, 1_000e8);

        vm.prank(seller);
        assetToken.approve(address(settlement), type(uint256).max);
        vm.prank(buyer);
        usdt.approve(address(settlement), type(uint256).max);
        vm.prank(buyer);
        wbtc.approve(address(settlement), type(uint256).max);
    }

    // ── Timelocked governance helpers ─────────────────────────────────────────────────

    function _settlementGrantRole(bytes32 role, address account) internal {
        vm.prank(admin);
        settlement.proposeGrantRole(role, account);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        settlement.executeGrantRole(role, account);
    }

    function _distributorGrantRole(bytes32 role, address account) internal {
        vm.prank(admin);
        distributor.proposeGrantRole(role, account);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        distributor.executeGrantRole(role, account);
    }

    /// @dev Switches the fee token through the timelock. Hostile and edge-case payment
    /// tokens can only reach the transfer legs as the configured fee token.
    function _useFeeToken(address token) internal {
        vm.prank(admin);
        settlement.proposeSetFeeToken(token);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        settlement.executeSetFeeToken(token);
    }

    /// @dev A fresh match id per settlement (internal: does not consume a pending prank).
    function _nextMatchId() internal returns (bytes16) {
        return bytes16(++matchCounter);
    }

    /// @dev A settlement deadline still open: one hour after the current block (internal:
    /// does not consume a pending prank).
    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + 1 hours);
    }

    // ── Listing helpers ────────────────────────────────────────────────────────────────

    /// @dev Creates a native instrument, submits its listing, approves it by paying the
    /// listing fee (spec §3.13; the treasury then withdraws that fee, so the distributor holds
    /// only this suite's trading fees), and issues `amount` to `to` through an approved batch.
    function _issueListedNative(IListingRegistry.AssetClass assetClass, address to, uint256 amount)
        internal
        returns (NativeAssetToken token)
    {
        // Resolve the factory BEFORE the prank: `registry.factory()` is itself an external
        // call and would consume it (see the note at the top of test/AssetToken.t.sol).
        AssetTokenFactory factory = registry.factory();
        vm.prank(issuer);
        token = NativeAssetToken(factory.createAssetToken("Acme Corp", "ACME", assetClass, DOC_HASH));
        vm.prank(issuer);
        registry.submitListing(address(token));
        _approveByFeeAndWithdraw(registry, distributor, listingAuthority, admin, makeAddr("listingFeeSink"), address(token));
        vm.prank(issuer);
        uint256 batchNo = registry.requestIssuance(address(token), amount, to, DOC_HASH);
        vm.prank(listingAuthority);
        registry.approveIssuance(address(token), batchNo);
    }

    function _listCurrency(address token) internal {
        vm.prank(listingAuthority);
        registry.listCurrency(token);
    }

    // ── Atomic settlement ──────────────────────────────────────────────────────────────

    function test_Settle_OnlyOperator() public {
        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, seller, settlementOperatorRole)
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_TransfersAssetAndPayment_USDT() public {
        uint256 paymentAmount = 1_000e6; // 1000 USDT, 6 casas decimais
        uint256 expectedFee = (paymentAmount * settlement.feeBps() + 9_999) / 10_000; // ceil

        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, paymentAmount, _deadline());

        assertEq(feeCharged, expectedFee);
        assertEq(assetToken.balanceOf(buyer), 10 ether);
        assertEq(assetToken.balanceOf(seller), 990 ether);
        assertEq(usdt.balanceOf(seller), paymentAmount - expectedFee);
        assertEq(usdt.balanceOf(address(distributor)), expectedFee);
        assertEq(usdt.balanceOf(buyer), 1_000_000e6 - paymentAmount);
    }

    /// @notice Fees are always in USDT, so the order book only pays in the fee token: an
    /// Approved Currency that is not the fee token (WBTC) is rejected before any transfer.
    function test_Settle_RevertsForApprovedCurrencyThatIsNotFeeToken() public {
        assertTrue(registry.isApproved(address(wbtc)));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.NotFeeToken.selector, address(wbtc)));
        settlement.settle(_nextMatchId(), address(assetToken), address(wbtc), buyer, seller, 5 ether, 1e8, _deadline());

        assertEq(assetToken.balanceOf(buyer), 0);
        assertEq(wbtc.balanceOf(seller), 0);
        assertEq(wbtc.balanceOf(address(distributor)), 0);
    }

    /// @notice The party receiving USDT (the seller) pays the fee, out of the USDT it
    /// receives; the buyer receives its asset leg in full.
    function test_Settle_SellerReceivingUsdtPaysTheFee() public {
        uint256 paymentAmount = 1_000e6;
        uint256 fee = (paymentAmount * settlement.feeBps() + 9_999) / 10_000; // ceil

        vm.prank(operator);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, paymentAmount, _deadline());

        assertEq(assetToken.balanceOf(buyer), 10 ether);
        assertEq(usdt.balanceOf(buyer), 1_000_000e6 - paymentAmount);
        assertEq(usdt.balanceOf(seller), paymentAmount - fee);
        assertEq(usdt.balanceOf(address(distributor)), fee);
    }

    function test_Settle_FeeMathExact() public {
        // Default feeBps = 50 (0.5%). 123_456_789 * 50 / 10_000 = 617_283.945, rounded UP.
        uint256 paymentAmount = 123_456_789;
        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1 ether, paymentAmount, _deadline());
        assertEq(feeCharged, 617_284);
        assertEq(usdt.balanceOf(seller), paymentAmount - 617_284);
        assertEq(usdt.balanceOf(address(distributor)), 617_284);
    }

    /// @notice An exact multiple is not rounded: 0.5% of 200 is exactly 1.
    function test_Settle_FeeIsExactWhenThereIsNoRemainder() public {
        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 200, _deadline());
        assertEq(feeCharged, 1);
    }

    /// @notice One unit above an exact multiple already costs one more unit of fee:
    /// 201 * 50 / 10_000 = 1.005 -> 2.
    function test_Settle_FeeRoundsUpOnAnyRemainder() public {
        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 201, _deadline());
        assertEq(feeCharged, 2);
        assertEq(usdt.balanceOf(seller), 199);
    }

    /// @notice An amount whose fee used to truncate to zero (199 * 50 / 10_000 = 0.995) now
    /// settles and pays a fee of 1: no amount trades fee-free while the fee is active.
    function test_Settle_SmallAmountPaysAFeeInsteadOfTruncatingToZero() public {
        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 199, _deadline());
        assertEq(feeCharged, 1);
        assertEq(usdt.balanceOf(seller), 198);
        assertEq(usdt.balanceOf(address(distributor)), 1);
    }

    /// @notice Fuzz: the fee is the smallest integer not below `paymentAmount * feeBps /
    /// 10_000`, whatever the fee rate up to the cap.
    function testFuzz_Settle_FeeIsTheCeiling(uint256 paymentAmount, uint16 feeBps_) public {
        paymentAmount = bound(paymentAmount, 2, 1_000_000e6);
        feeBps_ = uint16(bound(feeBps_, 0, settlement.MAX_FEE_BPS()));
        _setFeeBps(feeBps_);

        vm.prank(operator);
        uint256 fee = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, paymentAmount, _deadline());

        uint256 exact = paymentAmount * feeBps_;
        assertGe(fee * 10_000, exact);
        assertTrue(fee == 0 || (fee - 1) * 10_000 < exact);
        if (feeBps_ > 0) assertGt(fee, 0);
        assertEq(usdt.balanceOf(seller), paymentAmount - fee);
        assertGt(usdt.balanceOf(seller), 0);
    }

    function test_Settle_RevertsWithoutSellerAllowance() public {
        vm.prank(seller);
        assetToken.approve(address(settlement), 0);

        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(settlement), 0, 10 ether)
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsWithoutBuyerAllowance() public {
        vm.prank(buyer);
        usdt.approve(address(settlement), 0);

        vm.prank(operator);
        vm.expectRevert();
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsOnZeroAssetAmount() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroAmount.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 0, 1_000e6, _deadline());
    }

    function test_Settle_RevertsOnZeroPaymentAmount() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroAmount.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 0, _deadline());
    }

    function test_Settle_RevertsIfBuyerEqualsSeller() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.BuyerEqualsSeller.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), seller, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsOnZeroTokenAddress() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        settlement.settle(_nextMatchId(), address(0), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice The fee rounds up, so a 1-unit payment would be all fee (ceil(1 * 50 /
    /// 10_000) = 1): the seller, who receives the USDT, must be left with more than zero, or
    /// the asset would change hands for nothing.
    function test_Settle_RevertsWhenSellerWouldGetNothing() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroSellerProceeds.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 1, _deadline());

        assertEq(assetToken.balanceOf(buyer), 0);
        assertEq(usdt.balanceOf(address(distributor)), 0);
    }

    /// @notice The smallest payment that settles with an active fee is 2 units: fee 1,
    /// seller 1.
    function test_Settle_SmallestPaymentThatLeavesTheSellerSomething() public {
        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 2, _deadline());

        assertEq(feeCharged, 1);
        assertEq(usdt.balanceOf(seller), 1);
        assertEq(usdt.balanceOf(address(distributor)), 1);
    }

    function test_Settle_AllowsZeroFeeWhenFeeBpsIsZero() public {
        _setFeeBps(0);

        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 1, 1, _deadline());

        assertEq(feeCharged, 0);
        assertEq(usdt.balanceOf(address(distributor)), 0);
    }

    /// @notice `settle` stops under the protocol's shared pause (held by the registry), with
    /// the same error the registry raises.
    function test_Settle_RevertsWhenProtocolPaused() public {
        vm.prank(admin);
        registry.pause();

        vm.prank(operator);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertEq(assetToken.balanceOf(buyer), 0);
    }

    // ── Fee: hard cap and timelock ─────────────────────────────────────────────────────

    function _setFeeBps(uint16 newFeeBps) internal {
        vm.prank(admin);
        settlement.proposeSetFeeBps(newFeeBps);
        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        settlement.executeSetFeeBps(newFeeBps);
    }

    function test_FeeBps_CannotExceedCap() public {
        uint16 tooHigh = settlement.MAX_FEE_BPS() + 1;
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.FeeExceedsCap.selector, tooHigh));
        settlement.proposeSetFeeBps(tooHigh);
    }

    /// @notice Business rule: Niara charges at most 0.5%. The cap is 50 bps and the default
    /// fee sits exactly at it.
    function test_FeeBps_CapIs50BpsAndDefaultIsAtTheCap() public view {
        assertEq(settlement.MAX_FEE_BPS(), 50);
        assertEq(settlement.feeBps(), settlement.MAX_FEE_BPS());
    }

    /// @notice 51 bps, one above the cap, can be neither proposed nor executed.
    function test_FeeBps_51BpsIsRejected() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.FeeExceedsCap.selector, uint16(51)));
        settlement.proposeSetFeeBps(51);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.FeeExceedsCap.selector, uint16(51)));
        settlement.executeSetFeeBps(51);
    }

    /// @notice The old cap (100 bps) is no longer reachable.
    function test_FeeBps_100BpsIsRejected() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.FeeExceedsCap.selector, uint16(100)));
        settlement.proposeSetFeeBps(100);
    }

    /// @notice After being lowered, the fee can be brought back up to the cap, not above.
    function test_FeeBps_CanReturnToTheCapAfterBeingLowered() public {
        _setFeeBps(10);
        _setFeeBps(50);
        assertEq(settlement.feeBps(), 50);
    }

    function test_FeeBps_ChangeRequiresTimelock() public {
        vm.prank(admin);
        settlement.proposeSetFeeBps(30);

        vm.prank(admin);
        vm.expectRevert();
        settlement.executeSetFeeBps(30);
    }

    function test_FeeBps_ChangeSucceedsAfterDelay() public {
        _setFeeBps(30);
        assertEq(settlement.feeBps(), 30);
    }

    function test_CashbackDistributor_ChangeRequiresTimelock() public {
        CashbackDistributor newDistributor =
            new CashbackDistributor(admin, address(registry), TIMELOCK_DELAY, 1_000);

        vm.prank(admin);
        settlement.proposeSetCashbackDistributor(address(newDistributor));

        vm.prank(admin);
        vm.expectRevert();
        settlement.executeSetCashbackDistributor(address(newDistributor));

        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        settlement.executeSetCashbackDistributor(address(newDistributor));

        assertEq(address(settlement.cashbackDistributor()), address(newDistributor));
    }

    // ── Reentrancy ─────────────────────────────────────────────────────────────────────

    /// @notice The asset-side hook vector is closed structurally: a hostile asset token is
    /// not a factory token, so it can never be listed, and `settle` rejects it at the listing
    /// gate before any transfer (the hook never fires).
    function test_Settle_MaliciousAssetTokenIsRejectedByListingGate() public {
        MaliciousHookToken evilAsset = new MaliciousHookToken();
        evilAsset.mint(seller, 1_000 ether);

        vm.prank(issuer);
        vm.expectRevert(abi.encodeWithSelector(ListingRegistry.NotFactoryToken.selector, address(evilAsset)));
        registry.submitListing(address(evilAsset));

        vm.prank(seller);
        evilAsset.approve(address(settlement), type(uint256).max);
        evilAsset.armOnTransferFrom(
            address(settlement),
            abi.encodeWithSelector(
                settlement.settle.selector, REENTRANT_MATCH_ID, address(assetToken), address(usdt), buyer, seller, 1 ether, 100e6, _deadline()
            )
        );

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, address(evilAsset)));
        settlement.settle(_nextMatchId(), address(evilAsset), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertFalse(evilAsset.reentered());
        assertEq(evilAsset.balanceOf(buyer), 0);
    }

    function test_Settle_ReentrancyViaMaliciousPaymentToken_Reverts() public {
        MaliciousReentrantToken evilPayment = new MaliciousReentrantToken();
        evilPayment.mint(buyer, 1_000_000e6);
        _listCurrency(address(evilPayment));
        _useFeeToken(address(evilPayment));

        _settlementGrantRole(settlementOperatorRole, address(evilPayment));

        vm.prank(buyer);
        evilPayment.approve(address(settlement), type(uint256).max);

        bytes memory reentrantCall = abi.encodeWithSelector(
            settlement.settle.selector, REENTRANT_MATCH_ID, address(assetToken), address(evilPayment), buyer, seller, 10 ether, 1_000e6, _deadline()
        );
        evilPayment.arm(address(settlement), reentrantCall);

        uint256 sellerAssetBalanceBefore = assetToken.balanceOf(seller);

        vm.prank(operator);
        vm.expectRevert();
        settlement.settle(_nextMatchId(), address(assetToken), address(evilPayment), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertEq(assetToken.balanceOf(seller), sellerAssetBalanceBefore);
    }

    /// @dev Extracts the selector from raw return data (e.g. the error of a reverted call).
    function _selectorOf(bytes memory data) internal pure returns (bytes4 sel) {
        require(data.length >= 4, "return data has no selector");
        assembly {
            sel := mload(add(data, 32))
        }
    }

    /// @notice Checks-effects-interactions: `Settled` must be emitted before any
    /// transfer, so an off-chain indexer never sees a `Transfer` from this settlement
    /// (or from a re-entry it triggered) before the `Settled` itself.
    function test_Settle_EmitsSettledBeforeExternalTransfers() public {
        vm.recordLogs();

        vm.prank(operator);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 settledTopic = keccak256("Settled(bytes16,address,address,address,address,uint256,uint256,uint256)");
        bytes32 transferTopic = keccak256("Transfer(address,address,uint256)");

        uint256 settledIndex = type(uint256).max;
        uint256 firstTransferIndex = type(uint256).max;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == settledTopic && settledIndex == type(uint256).max) settledIndex = i;
            if (logs[i].topics[0] == transferTopic && firstTransferIndex == type(uint256).max) {
                firstTransferIndex = i;
            }
        }

        assertTrue(settledIndex != type(uint256).max, "Settled not emitted");
        assertTrue(firstTransferIndex != type(uint256).max, "no Transfer emitted");
        assertLt(settledIndex, firstTransferIndex);
        assertEq(settledIndex, 0);
    }

    /// @notice Cross-function reentrancy from a payment token with a hook: the re-entrant
    /// call dies at the guard (the first modifier) even before access control, and the
    /// legitimate settlement completes with consistent state.
    function test_Settle_CrossFunctionReentrancyFromHookIsBlockedByGuard() public {
        MaliciousHookToken evilPayment = new MaliciousHookToken();
        evilPayment.mint(buyer, 1_000_000e6);
        _listCurrency(address(evilPayment));
        _useFeeToken(address(evilPayment));

        vm.prank(buyer);
        evilPayment.approve(address(settlement), type(uint256).max);

        // The hostile token does NOT get SETTLEMENT_OPERATOR_ROLE: if `nonReentrant` were not
        // the first modifier, the observed error would be the access-control one.
        evilPayment.armOnTransferFrom(
            address(settlement),
            abi.encodeWithSelector(
                settlement.settle.selector, REENTRANT_MATCH_ID, address(assetToken), address(evilPayment), buyer, seller, 1 ether, 100e6, _deadline()
            )
        );

        uint256 sellerAssetBefore = assetToken.balanceOf(seller);

        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(evilPayment), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertTrue(evilPayment.reentered());
        assertFalse(evilPayment.reentrantSucceeded());
        assertEq(
            _selectorOf(evilPayment.reentrantReturnData()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector
        );
        assertTrue(
            _selectorOf(evilPayment.reentrantReturnData()) != IAccessControl.AccessControlUnauthorizedAccount.selector
        );

        // Only the legitimate settlement moved value; the re-entrant one moved nothing.
        assertEq(feeCharged, 5e6);
        assertEq(assetToken.balanceOf(seller), sellerAssetBefore - 10 ether);
        assertEq(assetToken.balanceOf(buyer), 10 ether);
        assertEq(evilPayment.balanceOf(seller), 995e6);
        assertEq(evilPayment.balanceOf(address(distributor)), 5e6);
    }

    // ── Shared protocol pause (held by the ListingRegistry) ───────────────────────────

    /// @notice NiaraSettlement has no pause of its own any more: `pause()` / `unpause()` do not
    /// exist on it, and `paused()` only mirrors the registry.
    function test_Pause_NoLocalPauseFunctions() public {
        vm.prank(admin);
        (bool pauseOk,) = address(settlement).call(abi.encodeWithSignature("pause()"));
        assertFalse(pauseOk);
        vm.prank(admin);
        (bool unpauseOk,) = address(settlement).call(abi.encodeWithSignature("unpause()"));
        assertFalse(unpauseOk);
        (bool roleOk,) = address(settlement).call(abi.encodeWithSignature("PAUSER_ROLE()"));
        assertFalse(roleOk);
    }

    function test_Paused_MirrorsRegistryPause() public {
        assertFalse(settlement.paused());
        vm.prank(admin);
        registry.pause();
        assertTrue(settlement.paused());
        vm.prank(admin);
        registry.unpause();
        assertFalse(settlement.paused());
    }

    /// @notice Modifier order: `nonReentrant`, then the role, then the pause. A caller without
    /// the operator role gets the access-control error even while paused.
    function test_Settle_RoleCheckedBeforePause() public {
        vm.prank(admin);
        registry.pause();

        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, seller, settlementOperatorRole)
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice End to end: the registry pause blocks `settle`; unpausing restores it.
    function test_PauseUnpause_EndToEnd_BlocksThenRestoresSettle() public {
        vm.prank(admin);
        registry.pause();
        assertTrue(settlement.paused());

        vm.prank(operator);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        vm.prank(admin);
        registry.unpause();
        assertFalse(settlement.paused());

        vm.prank(operator);
        uint256 feeCharged = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertGt(feeCharged, 0);
        assertEq(assetToken.balanceOf(buyer), 10 ether);
    }

    // ── Zero address guards ────────────────────────────────────────────────────────────

    function test_Constructor_RevertsForZeroAdmin() public {
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        new NiaraSettlement(address(0), address(distributor), address(registry), address(usdt), TIMELOCK_DELAY);
    }

    function test_Constructor_RevertsForZeroCashbackDistributor() public {
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        new NiaraSettlement(admin, address(0), address(registry), address(usdt), TIMELOCK_DELAY);
    }

    function test_Constructor_RevertsForZeroListingRegistry() public {
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        new NiaraSettlement(admin, address(distributor), address(0), address(usdt), TIMELOCK_DELAY);
    }

    function test_Constructor_RevertsForZeroFeeToken() public {
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        new NiaraSettlement(admin, address(distributor), address(registry), address(0), TIMELOCK_DELAY);
    }

    function test_Constructor_SetsFeeToken() public view {
        assertEq(settlement.feeToken(), address(usdt));
    }

    // ── Fee token (USDT): timelocked switch ────────────────────────────────────────────

    function test_ProposeSetFeeToken_OnlyAdmin() public {
        bytes32 adminRole = settlement.DEFAULT_ADMIN_ROLE();
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, operator, adminRole)
        );
        settlement.proposeSetFeeToken(address(wbtc));
    }

    function test_ExecuteSetFeeToken_OnlyAdmin() public {
        vm.prank(admin);
        settlement.proposeSetFeeToken(address(wbtc));
        vm.warp(block.timestamp + TIMELOCK_DELAY);

        bytes32 adminRole = settlement.DEFAULT_ADMIN_ROLE();
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, operator, adminRole)
        );
        settlement.executeSetFeeToken(address(wbtc));
    }

    function test_ProposeSetFeeToken_RevertsForZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        settlement.proposeSetFeeToken(address(0));
    }

    function test_FeeToken_ChangeRequiresTimelock() public {
        vm.prank(admin);
        uint256 executeAfter = settlement.proposeSetFeeToken(address(wbtc));
        assertEq(executeAfter, block.timestamp + TIMELOCK_DELAY);

        bytes32 actionId = keccak256(abi.encode("SET_FEE_TOKEN", address(wbtc)));
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(TimelockedAccessControl.TimelockNotElapsed.selector, actionId, executeAfter)
        );
        settlement.executeSetFeeToken(address(wbtc));
        assertEq(settlement.feeToken(), address(usdt));
    }

    function test_ExecuteSetFeeToken_RevertsWithoutProposal() public {
        bytes32 actionId = keccak256(abi.encode("SET_FEE_TOKEN", address(wbtc)));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(TimelockedAccessControl.ActionNotPending.selector, actionId));
        settlement.executeSetFeeToken(address(wbtc));
    }

    function test_FeeToken_ChangeEmitsEvents() public {
        vm.expectEmit(true, false, false, true, address(settlement));
        emit NiaraSettlement.FeeTokenChangeProposed(address(wbtc), block.timestamp + TIMELOCK_DELAY);
        vm.prank(admin);
        settlement.proposeSetFeeToken(address(wbtc));

        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.expectEmit(true, true, false, true, address(settlement));
        emit NiaraSettlement.FeeTokenChanged(address(usdt), address(wbtc));
        vm.prank(admin);
        settlement.executeSetFeeToken(address(wbtc));
        assertEq(settlement.feeToken(), address(wbtc));
    }

    /// @notice After a fee-token switch the old token can no longer be paid in, the new one
    /// settles (it is an Approved Currency), and cashback already credited in the old token
    /// stays withdrawable: the distributor keeps balances per token.
    function test_FeeToken_SwitchMovesSettlementToNewTokenAndKeepsOldCashback() public {
        vm.prank(operator);
        uint256 oldFee = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        uint256 oldCashback = (oldFee * distributor.cashbackBps()) / 10_000;
        assertEq(distributor.cashbackBalance(address(assetToken), address(usdt)), oldCashback);

        _useFeeToken(address(wbtc));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.NotFeeToken.selector, address(usdt)));
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        vm.prank(operator);
        uint256 newFee = settlement.settle(_nextMatchId(), address(assetToken), address(wbtc), buyer, seller, 5 ether, 1e8, _deadline());
        assertEq(wbtc.balanceOf(address(distributor)), newFee);
        assertEq(wbtc.balanceOf(seller), 1e8 - newFee);

        vm.prank(issuer);
        distributor.withdraw(address(assetToken), address(usdt));
        assertEq(usdt.balanceOf(issuer), oldCashback);
    }

    function test_Constructor_SetsListingRegistry() public view {
        assertEq(address(settlement.listingRegistry()), address(registry));
    }

    // ── Listing gate: asset must be an Approved Equity listing ─────────────────────────

    function test_Settle_RevertsForUnlistedAsset() public {
        MockUSDT unlisted = new MockUSDT();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, address(unlisted)));
        settlement.settle(_nextMatchId(), address(unlisted), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForPendingAsset() public {
        AssetTokenFactory factory = registry.factory();
        vm.prank(issuer);
        address pending = factory.createAssetToken("Pending", "PND", IListingRegistry.AssetClass.Equity, DOC_HASH);
        vm.prank(issuer);
        registry.submitListing(pending);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, pending));
        settlement.settle(_nextMatchId(), pending, address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice A listing whose fee is quoted but not paid is not tradable (spec §3.13).
    function test_Settle_RevertsForQuotedAsset() public {
        AssetTokenFactory factory = registry.factory();
        vm.prank(issuer);
        address quoted = factory.createAssetToken("Quoted", "QTD", IListingRegistry.AssetClass.Equity, DOC_HASH);
        vm.prank(issuer);
        registry.submitListing(quoted);
        vm.prank(listingAuthority);
        registry.quoteListing(quoted, 1_000_000e6, 10, uint64(block.timestamp + 1 days));
        assertEq(uint8(registry.getListing(quoted).status), uint8(IListingRegistry.ListingStatus.Quoted));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, quoted));
        settlement.settle(_nextMatchId(), quoted, address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForSuspendedAsset() public {
        vm.prank(listingAuthority);
        registry.suspendListing(address(assetToken));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, address(assetToken)));
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_ResumesAfterReapproval() public {
        vm.prank(listingAuthority);
        registry.suspendListing(address(assetToken));
        vm.prank(listingAuthority);
        registry.approveListing(address(assetToken));

        vm.prank(operator);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertEq(assetToken.balanceOf(buyer), 10 ether);
    }

    function test_Settle_RevertsForDelistedAsset() public {
        vm.prank(listingAuthority);
        registry.delist(address(assetToken));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, address(assetToken)));
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForApprovedFixedIncome() public {
        NativeAssetToken bond = _issueListedNative(IListingRegistry.AssetClass.FixedIncome, seller, 100 ether);
        vm.prank(seller);
        bond.approve(address(settlement), type(uint256).max);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetNotEquity.selector, address(bond)));
        settlement.settle(_nextMatchId(), address(bond), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForApprovedCredit() public {
        NativeAssetToken loan = _issueListedNative(IListingRegistry.AssetClass.Credit, seller, 100 ether);
        vm.prank(seller);
        loan.approve(address(settlement), type(uint256).max);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetNotEquity.selector, address(loan)));
        settlement.settle(_nextMatchId(), address(loan), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice An Approved Currency is not an order-book asset: USDT cannot be the "asset"
    /// leg (Currency trades P2P), so it can never reach the cashback path through settle.
    function test_Settle_RevertsForCurrencyAsAsset() public {
        usdt.mint(seller, 1_000e6);
        vm.prank(seller);
        usdt.approve(address(settlement), type(uint256).max);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetNotEquity.selector, address(usdt)));
        settlement.settle(_nextMatchId(), address(usdt), address(usdt), buyer, seller, 10e6, 1e6, _deadline());
        assertEq(distributor.cashbackBalance(address(usdt), address(usdt)), 0);
    }

    /// @notice A backed AssetToken (BackingGateway path) is not a factory token, so it cannot
    /// be listed and cannot settle in v1.
    function test_Settle_RevertsForBackedAssetToken() public {
        MockBackingGateway gateway = new MockBackingGateway();
        AssetToken backed = new AssetToken(
            "Apple Inc. - Niara Tokenized Equity",
            "nAAPL",
            "AAPL",
            AssetToken.AssetClass.EQUITY,
            "US",
            issuer,
            admin,
            TIMELOCK_DELAY
        );
        gateway.setTotalAttested(address(backed), 1 ether);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.AssetListingNotApproved.selector, address(backed)));
        settlement.settle(_nextMatchId(), address(backed), address(usdt), buyer, seller, 1 ether, 1_000e6, _deadline());
    }

    // ── Listing gate: payment token must be an Approved Currency listing ───────────────

    function test_Settle_RevertsForUnlistedPaymentToken() public {
        MockUSDT unlisted = new MockUSDT();
        // Even as the configured fee token, an unlisted token cannot be paid in.
        _useFeeToken(address(unlisted));
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(NiaraSettlement.PaymentTokenNotApprovedCurrency.selector, address(unlisted))
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(unlisted), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForSuspendedCurrency() public {
        vm.prank(listingAuthority);
        registry.suspendListing(address(usdt));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.PaymentTokenNotApprovedCurrency.selector, address(usdt)));
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsForDelistedCurrency() public {
        vm.prank(listingAuthority);
        registry.delist(address(usdt));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.PaymentTokenNotApprovedCurrency.selector, address(usdt)));
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice An Approved non-Currency listing (here another Equity) is not a valid
    /// payment token.
    function test_Settle_RevertsForApprovedEquityAsPaymentToken() public {
        NativeAssetToken other = _issueListedNative(IListingRegistry.AssetClass.Equity, buyer, 1_000 ether);
        vm.prank(buyer);
        other.approve(address(settlement), type(uint256).max);
        _useFeeToken(address(other));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.PaymentTokenNotApprovedCurrency.selector, address(other)));
        settlement.settle(_nextMatchId(), address(assetToken), address(other), buyer, seller, 10 ether, 100 ether, _deadline());
    }

    // ── Balance-delta check ────────────────────────────────────────────────────────────

    /// @notice A listed fee-on-transfer payment token can never break
    /// `paymentAmount == sellerProceeds + feeCharged`: the seller leg delivers less than
    /// requested and the whole settlement reverts.
    function test_Settle_RevertsForFeeOnTransferPaymentToken() public {
        MockFeeOnTransferToken fot = new MockFeeOnTransferToken(100); // 1% burned per transfer
        fot.mint(buyer, 1_000_000e6);
        _listCurrency(address(fot));
        _useFeeToken(address(fot));
        vm.prank(buyer);
        fot.approve(address(settlement), type(uint256).max);

        uint256 paymentAmount = 1_000e6;
        uint256 fee = (paymentAmount * settlement.feeBps() + 9_999) / 10_000; // ceil
        uint256 sellerProceeds = paymentAmount - fee;
        uint256 delivered = sellerProceeds - (sellerProceeds * 100) / 10_000;

        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                NiaraSettlement.TransferAmountMismatch.selector, address(fot), sellerProceeds, delivered
            )
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(fot), buyer, seller, 10 ether, paymentAmount, _deadline());

        assertEq(fot.balanceOf(seller), 0);
        assertEq(assetToken.balanceOf(buyer), 0);
    }

    /// @notice If a token leaves the receiver with a lower balance than before, the received
    /// amount counts as zero and the settlement reverts.
    function test_Settle_RevertsWhenReceiverBalanceDecreases() public {
        MockFeeOnTransferToken shrink = new MockFeeOnTransferToken(0);
        shrink.mint(buyer, 1_000_000e6);
        shrink.mint(seller, 1_000_000e6);
        shrink.setDrainReceiver(true);
        _listCurrency(address(shrink));
        _useFeeToken(address(shrink));
        vm.prank(buyer);
        shrink.approve(address(settlement), type(uint256).max);

        uint256 paymentAmount = 1_000e6;
        uint256 sellerProceeds = paymentAmount - (paymentAmount * settlement.feeBps() + 9_999) / 10_000; // ceil

        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(NiaraSettlement.TransferAmountMismatch.selector, address(shrink), sellerProceeds, 0)
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(shrink), buyer, seller, 10 ether, paymentAmount, _deadline());
    }

    /// @notice With `feeBps = 0` the fee leg is skipped and a fee-on-transfer token still
    /// fails on the seller leg.
    function test_Settle_FeeOnTransferRevertsEvenWithZeroFee() public {
        _setFeeBps(0);
        MockFeeOnTransferToken fot = new MockFeeOnTransferToken(50);
        fot.mint(buyer, 1_000_000e6);
        _listCurrency(address(fot));
        _useFeeToken(address(fot));
        vm.prank(buyer);
        fot.approve(address(settlement), type(uint256).max);

        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(NiaraSettlement.TransferAmountMismatch.selector, address(fot), 1_000e6, 995e6)
        );
        settlement.settle(_nextMatchId(), address(assetToken), address(fot), buyer, seller, 10 ether, 1_000e6, _deadline());
    }

    /// @notice Fuzz: for any successful settlement, what the seller and the distributor
    /// received sums exactly to `paymentAmount`.
    function testFuzz_Settle_PaymentEqualsSellerPlusFee(uint256 paymentAmount, uint256 assetAmount) public {
        paymentAmount = bound(paymentAmount, 2, 1_000_000e6); // 2 is the smallest that leaves the seller something
        assetAmount = bound(assetAmount, 1, 1_000 ether);

        uint256 sellerBefore = usdt.balanceOf(seller);
        uint256 distributorBefore = usdt.balanceOf(address(distributor));
        uint256 buyerBefore = usdt.balanceOf(buyer);

        vm.prank(operator);
        uint256 fee = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, assetAmount, paymentAmount, _deadline());

        uint256 sellerGot = usdt.balanceOf(seller) - sellerBefore;
        uint256 distributorGot = usdt.balanceOf(address(distributor)) - distributorBefore;
        assertEq(sellerGot + distributorGot, paymentAmount);
        assertEq(distributorGot, fee);
        assertGt(fee, 0);
        assertGt(sellerGot, 0);
        assertEq(buyerBefore - usdt.balanceOf(buyer), paymentAmount);
        assertEq(assetToken.balanceOf(buyer), assetAmount);
    }

    /// @notice Cashback still flows to the native issuer through the unchanged distributor.
    function test_Settle_CreditsCashbackToNativeIssuer() public {
        vm.prank(operator);
        uint256 fee = settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        uint256 expectedCashback = (fee * distributor.cashbackBps()) / 10_000;
        assertGt(expectedCashback, 0);
        assertEq(distributor.cashbackBalance(address(assetToken), address(usdt)), expectedCashback);
        // Currency listings never accrue cashback.
        assertEq(distributor.cashbackBalance(address(usdt), address(usdt)), 0);

        vm.prank(issuer);
        distributor.withdraw(address(assetToken), address(usdt));
        assertEq(usdt.balanceOf(issuer), expectedCashback);
    }

    function test_Settle_RevertsOnZeroBuyer() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), address(0), seller, 10 ether, 1_000e6, _deadline());
    }

    function test_Settle_RevertsOnZeroSeller() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        settlement.settle(_nextMatchId(), address(assetToken), address(usdt), buyer, address(0), 10 ether, 1_000e6, _deadline());
    }

    function test_ProposeSetCashbackDistributor_RevertsForZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert(NiaraSettlement.ZeroAddress.selector);
        settlement.proposeSetCashbackDistributor(address(0));
    }

    // ── Defensive cap guard (redundant with the cap already checked in propose) ────────

    /// @notice `executeSetFeeBps` validates the cap BEFORE consuming the pending proposal;
    /// this guard fires even without any `proposeSetFeeBps` having been made (which would
    /// already block scheduling a value above the cap). Called directly to cover this
    /// defensive check, currently unreachable through the normal propose→execute flow.
    function test_ExecuteSetFeeBps_DefensiveCapCheck_RevertsWithoutNeedingProposal() public {
        uint16 tooHigh = settlement.MAX_FEE_BPS() + 1;
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.FeeExceedsCap.selector, tooHigh));
        settlement.executeSetFeeBps(tooHigh);
    }

    // ── Replay protection (one settlement per match id) ───────────────────────────────

    bytes16 internal constant MATCH_ID = bytes16(keccak256("match-0001"));

    function test_Settle_MarksMatchSettledAndEmitsMatchId() public {
        assertFalse(settlement.settledMatches(MATCH_ID));
        uint256 fee = (1_000e6 * uint256(settlement.feeBps()) + 9_999) / 10_000; // ceil

        vm.expectEmit(true, true, true, true, address(settlement));
        emit NiaraSettlement.Settled(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, fee);
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertTrue(settlement.settledMatches(MATCH_ID));
    }

    /// @notice Settling the same match id twice reverts, even with allowances and balances
    /// that would cover a second settlement, and moves nothing.
    function test_Settle_RevertsOnReplayedMatchId() public {
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        uint256 buyerAsset = assetToken.balanceOf(buyer);
        uint256 sellerUsdt = usdt.balanceOf(seller);
        uint256 distributorUsdt = usdt.balanceOf(address(distributor));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.MatchAlreadySettled.selector, MATCH_ID));
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertEq(assetToken.balanceOf(buyer), buyerAsset);
        assertEq(usdt.balanceOf(seller), sellerUsdt);
        assertEq(usdt.balanceOf(address(distributor)), distributorUsdt);
    }

    /// @notice The guard is on the id alone: different terms or parties cannot reuse it.
    function test_Settle_ReplayRevertsWithDifferentTerms() public {
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        usdt.mint(seller, 1_000e6);
        vm.prank(seller);
        usdt.approve(address(settlement), type(uint256).max);
        vm.prank(buyer);
        assetToken.approve(address(settlement), type(uint256).max);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.MatchAlreadySettled.selector, MATCH_ID));
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), seller, buyer, 1 ether, 50e6, _deadline());
    }

    /// @notice A settlement that reverts does not consume its match id: once the cause is
    /// gone (here, the pause), the same match settles.
    function test_Settle_RevertedSettlementDoesNotConsumeMatchId() public {
        vm.prank(admin);
        registry.pause();
        vm.prank(operator);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertFalse(settlement.settledMatches(MATCH_ID));

        vm.prank(admin);
        registry.unpause();
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertTrue(settlement.settledMatches(MATCH_ID));
    }

    function test_Settle_DistinctMatchIdsSettleIndependently() public {
        bytes16 otherId = bytes16(keccak256("match-0002"));
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        vm.prank(operator);
        settlement.settle(otherId, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertTrue(settlement.settledMatches(MATCH_ID));
        assertTrue(settlement.settledMatches(otherId));
        assertEq(assetToken.balanceOf(buyer), 20 ether);
    }

    /// @notice The all-zero id is what an unset id looks like, never a real match UUID: it is
    /// rejected before anything else is checked, nothing moves and it is not marked settled.
    function test_Settle_RevertsForZeroMatchId() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroMatchId.selector);
        settlement.settle(bytes16(0), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertFalse(settlement.settledMatches(bytes16(0)));
        assertEq(assetToken.balanceOf(buyer), 0);
        assertEq(usdt.balanceOf(seller), 0);
        assertEq(usdt.balanceOf(address(distributor)), 0);
    }

    /// @notice The smallest non-zero id is a valid id.
    function test_Settle_SmallestNonZeroMatchIdSettles() public {
        bytes16 one = bytes16(uint128(1));
        vm.prank(operator);
        settlement.settle(one, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, _deadline());
        assertTrue(settlement.settledMatches(one));
    }

    /// @notice Checks-effects-interactions: the match is already marked settled when the
    /// first external transfer hands control to a hostile token's hook.
    function test_Settle_MatchMarkedSettledBeforeExternalTransfers() public {
        MaliciousHookToken evilPayment = new MaliciousHookToken();
        evilPayment.mint(buyer, 1_000_000e6);
        _listCurrency(address(evilPayment));
        _useFeeToken(address(evilPayment));
        vm.prank(buyer);
        evilPayment.approve(address(settlement), type(uint256).max);

        evilPayment.armOnTransferFrom(
            address(settlement), abi.encodeWithSelector(settlement.settledMatches.selector, MATCH_ID)
        );

        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(evilPayment), buyer, seller, 10 ether, 1_000e6, _deadline());

        assertTrue(evilPayment.reentered());
        assertTrue(evilPayment.reentrantSucceeded());
        assertTrue(abi.decode(evilPayment.reentrantReturnData(), (bool)));
    }

    // ── Settlement deadline (spec §2: a match never settles after its expiry) ─────────

    /// @dev Asserts the operator's settlement of `MATCH_ID` (10 shares for 1,000 USDT) reverts
    /// with `reason` and leaves no trace: not marked settled, nothing moved.
    function _assertSettleRevertsUntouched(uint64 deadline, bytes memory reason) internal {
        uint256 sellerAsset = assetToken.balanceOf(seller);
        uint256 buyerUsdt = usdt.balanceOf(buyer);
        vm.prank(operator);
        vm.expectRevert(reason);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);
        assertFalse(settlement.settledMatches(MATCH_ID));
        assertEq(assetToken.balanceOf(seller), sellerAsset);
        assertEq(usdt.balanceOf(buyer), buyerUsdt);
        assertEq(usdt.balanceOf(address(distributor)), 0);
    }

    /// @notice The deadline is inclusive: a settlement mined in the deadline's own second
    /// settles.
    function test_Settle_SettlesAtExactlyTheDeadline() public {
        uint64 deadline = uint64(block.timestamp + 10 minutes);
        vm.warp(deadline);

        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);

        assertTrue(settlement.settledMatches(MATCH_ID));
        assertEq(assetToken.balanceOf(buyer), 10 ether);
    }

    /// @notice One second after the deadline the same settlement reverts `SettlementExpired`
    /// (match id, deadline, block timestamp), is not marked settled and moves nothing.
    function test_Settle_RevertsOneSecondAfterTheDeadline() public {
        uint64 deadline = uint64(block.timestamp + 10 minutes);
        vm.warp(uint256(deadline) + 1);

        _assertSettleRevertsUntouched(
            deadline,
            abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, MATCH_ID, deadline, uint256(deadline) + 1)
        );
    }

    /// @notice A pending settlement mined long after its match expired cannot settle.
    function test_Settle_RevertsLongAfterTheDeadline() public {
        uint64 deadline = uint64(block.timestamp + 10 minutes);
        vm.warp(uint256(deadline) + 30 days);

        _assertSettleRevertsUntouched(
            deadline,
            abi.encodeWithSelector(
                NiaraSettlement.SettlementExpired.selector, MATCH_ID, deadline, uint256(deadline) + 30 days
            )
        );
    }

    /// @notice A zero deadline is what an unset deadline looks like: rejected as `ZeroDeadline`,
    /// not reported as an expiry.
    function test_Settle_RevertsForZeroDeadline() public {
        _assertSettleRevertsUntouched(0, abi.encodeWithSelector(NiaraSettlement.ZeroDeadline.selector));
    }

    /// @notice The zero check does not depend on the clock: at block timestamp 0, where
    /// `block.timestamp > deadline` would not catch it, a zero deadline is still refused.
    function test_Settle_RevertsForZeroDeadlineEvenAtTimestampZero() public {
        vm.warp(0);
        _assertSettleRevertsUntouched(0, abi.encodeWithSelector(NiaraSettlement.ZeroDeadline.selector));
    }

    /// @notice The match-id checks come first: a zero id with a zero deadline reports
    /// `ZeroMatchId`.
    function test_Settle_ZeroMatchIdIsCheckedBeforeTheDeadline() public {
        vm.prank(operator);
        vm.expectRevert(NiaraSettlement.ZeroMatchId.selector);
        settlement.settle(bytes16(0), address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, 0);
    }

    /// @notice The replay guard comes before the deadline: replaying a match that already
    /// settled reports `MatchAlreadySettled` even once its deadline has passed, so the engine
    /// reads it as settled, not as expired.
    function test_Settle_ReplayAfterTheDeadlineStillReportsAlreadySettled() public {
        uint64 deadline = uint64(block.timestamp + 10 minutes);
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);

        vm.warp(uint256(deadline) + 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NiaraSettlement.MatchAlreadySettled.selector, MATCH_ID));
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);
    }

    /// @notice The deadline is checked before every external call of the body: an expired
    /// match never reads a listing nor calls a token, so it reverts `SettlementExpired` even
    /// for an unlisted asset (the listing gate is never reached).
    function test_Settle_ExpiredMatchMakesNoExternalCall() public {
        uint64 deadline = uint64(block.timestamp);
        vm.warp(uint256(deadline) + 1);
        address unlisted = makeAddr("unlistedAsset");

        vm.expectCall(address(registry), abi.encodeWithSelector(registry.getListing.selector), 0);
        vm.expectCall(address(assetToken), abi.encodeWithSelector(assetToken.transferFrom.selector), 0);
        vm.expectCall(address(usdt), abi.encodeWithSelector(usdt.transferFrom.selector), 0);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, MATCH_ID, deadline, uint256(deadline) + 1)
        );
        settlement.settle(MATCH_ID, unlisted, address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);
    }

    /// @notice Fuzz over deadlines and block timestamps: zero is always `ZeroDeadline`; any
    /// other deadline settles while `block.timestamp <= deadline` and reverts
    /// `SettlementExpired` from the next second on, moving nothing.
    function testFuzz_Settle_DeadlineAgainstBlockTimestamp(uint64 deadline, uint64 timestamp) public {
        vm.warp(timestamp);

        if (deadline == 0) {
            _assertSettleRevertsUntouched(0, abi.encodeWithSelector(NiaraSettlement.ZeroDeadline.selector));
        } else if (timestamp > deadline) {
            _assertSettleRevertsUntouched(
                deadline,
                abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, MATCH_ID, deadline, uint256(timestamp))
            );
        } else {
            vm.prank(operator);
            settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);
            assertTrue(settlement.settledMatches(MATCH_ID));
            assertEq(assetToken.balanceOf(buyer), 10 ether);
        }
    }

    /// @notice Fuzz around the boundary: for any non-zero deadline, the deadline's own second
    /// settles and the following second reverts.
    function testFuzz_Settle_DeadlineBoundaryIsInclusive(uint64 deadline) public {
        deadline = uint64(bound(deadline, 1, type(uint64).max - 1));
        uint256 snapshot = vm.snapshotState();

        vm.warp(uint256(deadline) + 1);
        _assertSettleRevertsUntouched(
            deadline,
            abi.encodeWithSelector(NiaraSettlement.SettlementExpired.selector, MATCH_ID, deadline, uint256(deadline) + 1)
        );

        vm.revertToState(snapshot);
        vm.warp(deadline);
        vm.prank(operator);
        settlement.settle(MATCH_ID, address(assetToken), address(usdt), buyer, seller, 10 ether, 1_000e6, deadline);
        assertTrue(settlement.settledMatches(MATCH_ID));
    }
}
