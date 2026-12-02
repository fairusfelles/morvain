// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Comptroller} from "../src/Comptroller.sol";
import {Market} from "../src/Market.sol";
import {JumpRateModel} from "../src/JumpRateModel.sol";
import {SimplePriceOracle} from "../src/SimplePriceOracle.sol";
import {WzkLTC} from "../src/WzkLTC.sol";
import {TestToken} from "../src/TestToken.sol";

contract LendingTest is Test {
    Comptroller internal comptroller;
    SimplePriceOracle internal oracle;
    JumpRateModel internal rateModel;
    WzkLTC internal wzkltc;
    TestToken internal tUSD;
    TestToken internal tETH;
    TestToken internal tBTC;

    Market internal mZKLTC;
    Market internal mUSD;
    Market internal mETH;
    Market internal mBTC;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal supplier = makeAddr("supplier");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal liquidator = makeAddr("liquidator");

    uint256 internal constant PRICE_ZKLTC = 100e18;
    uint256 internal constant PRICE_USD = 1e18;
    uint256 internal constant PRICE_ETH = 3000e18;
    uint256 internal constant PRICE_BTC = 100_000e18;

    function setUp() public {
        vm.startPrank(admin);
        oracle = new SimplePriceOracle(admin, 7 days);
        rateModel = new JumpRateModel(0.02e18, 0.18e18, 4e18, 0.8e18);
        comptroller = new Comptroller(admin, address(oracle));
        comptroller.setPauseGuardian(guardian);

        wzkltc = new WzkLTC();
        tUSD = new TestToken("Test USD", "tUSD", 6, 10_000e6, 1 hours, admin);
        tETH = new TestToken("Test Ether", "tETH", 18, 10e18, 1 hours, admin);
        tBTC = new TestToken("Test Bitcoin", "tBTC", 8, 1e8, 1 hours, admin);

        oracle.setPrice(address(wzkltc), PRICE_ZKLTC);
        oracle.setPrice(address(tUSD), PRICE_USD);
        oracle.setPrice(address(tETH), PRICE_ETH);
        oracle.setPrice(address(tBTC), PRICE_BTC);

        mZKLTC = new Market(address(wzkltc), address(comptroller), address(rateModel), 0.1e18, "Lending zkLTC", "lmZKLTC", admin);
        mUSD = new Market(address(tUSD), address(comptroller), address(rateModel), 0.1e18, "Lending tUSD", "lmUSD", admin);
        mETH = new Market(address(tETH), address(comptroller), address(rateModel), 0.1e18, "Lending tETH", "lmETH", admin);
        mBTC = new Market(address(tBTC), address(comptroller), address(rateModel), 0.1e18, "Lending tBTC", "lmBTC", admin);

        comptroller.supportMarket(address(mZKLTC));
        comptroller.supportMarket(address(mUSD));
        comptroller.supportMarket(address(mETH));
        comptroller.supportMarket(address(mBTC));

        comptroller.setCollateralFactor(address(mZKLTC), 0.7e18);
        comptroller.setCollateralFactor(address(mUSD), 0.85e18);
        comptroller.setCollateralFactor(address(mETH), 0.75e18);
        comptroller.setCollateralFactor(address(mBTC), 0.75e18);

        comptroller.setBorrowCap(address(mZKLTC), 50_000e18);
        comptroller.setBorrowCap(address(mUSD), 1_000_000e6);
        comptroller.setBorrowCap(address(mETH), 1_000e18);
        comptroller.setBorrowCap(address(mBTC), 100e8);
        vm.stopPrank();

        // Seed tUSD liquidity.
        vm.startPrank(admin);
        tUSD.mint(supplier, 500_000e6);
        tETH.mint(supplier, 100e18);
        tBTC.mint(supplier, 10e8);
        vm.stopPrank();

        vm.startPrank(supplier);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.mint(500_000e6);
        tETH.approve(address(mETH), type(uint256).max);
        mETH.mint(100e18);
        tBTC.approve(address(mBTC), type(uint256).max);
        mBTC.mint(10e8);
        vm.stopPrank();
    }

    // -------------------------------------------------------------- helpers
    function _giveWzkltc(address user, uint256 amount) internal {
        vm.deal(user, amount);
        vm.prank(user);
        wzkltc.deposit{value: amount}();
    }

    function _supplyAndEnter(address user, Market market, address token, uint256 amount) internal {
        if (token == address(wzkltc)) {
            _giveWzkltc(user, amount);
        }
        vm.startPrank(user);
        // TestToken balances are minted by admin in specific tests; assume funded.
        _approve(token, address(market), amount);
        market.mint(amount);
        address[] memory markets = new address[](1);
        markets[0] = address(market);
        comptroller.enterMarkets(markets);
        vm.stopPrank();
    }

    function _approve(address token, address spender, uint256 amount) internal {
        (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, amount));
        require(ok, "approve failed");
    }

    function _aliceCollateralAndBorrow(uint256 borrowAmount) internal {
        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 10e18); // $1,000 collateral, $700 capacity
        vm.prank(alice);
        mUSD.borrow(borrowAmount);
    }

    // -------------------------------------------------------------- supply / redeem
    function test_SupplyAndRedeem() public {
        vm.prank(admin);
        tUSD.mint(alice, 1_000e6);

        vm.startPrank(alice);
        tUSD.approve(address(mUSD), 1_000e6);
        uint256 shares = mUSD.mint(1_000e6);
        assertGt(shares, 0);
        assertEq(mUSD.balanceOf(alice), shares);

        uint256 before = tUSD.balanceOf(alice);
        uint256 redeemed = mUSD.redeem(shares / 2);
        assertApproxEqAbs(redeemed, 500e6, 2);
        assertEq(tUSD.balanceOf(alice), before + redeemed);
        vm.stopPrank();
    }

    function test_RedeemUnderlyingExact() public {
        vm.prank(admin);
        tUSD.mint(alice, 1_000e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), 1_000e6);
        mUSD.mint(1_000e6);
        uint256 sharesBurned = mUSD.redeemUnderlying(250e6);
        assertGt(sharesBurned, 0);
        assertEq(tUSD.balanceOf(alice), 250e6);
        vm.stopPrank();
    }

    function test_FullRedeem() public {
        vm.prank(admin);
        tUSD.mint(alice, 777e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), 777e6);
        uint256 shares = mUSD.mint(777e6);
        uint256 redeemed = mUSD.redeem(shares);
        assertApproxEqAbs(redeemed, 777e6, 2);
        assertEq(mUSD.balanceOf(alice), 0);
        vm.stopPrank();
    }

    function test_ZeroAmountsRevert() public {
        vm.startPrank(alice);
        vm.expectRevert(Market.ZeroAmount.selector);
        mUSD.mint(0);
        vm.expectRevert(Market.ZeroAmount.selector);
        mUSD.redeem(0);
        vm.expectRevert(Market.ZeroAmount.selector);
        mUSD.borrow(0);
        vm.stopPrank();
    }

    // -------------------------------------------------------------- borrow / repay
    function test_BorrowAndRepay() public {
        _aliceCollateralAndBorrow(500e6);
        assertEq(mUSD.borrowBalanceStored(alice), 500e6);
        assertEq(tUSD.balanceOf(alice), 500e6);

        vm.startPrank(alice);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.repayBorrow(200e6);
        assertEq(mUSD.borrowBalanceStored(alice), 300e6);
        mUSD.repayBorrow(type(uint256).max);
        assertEq(mUSD.borrowBalanceStored(alice), 0);
        vm.stopPrank();
    }

    function test_RepayAboveBalanceCapped() public {
        _aliceCollateralAndBorrow(500e6);
        vm.prank(admin);
        tUSD.mint(alice, 10_000e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), type(uint256).max);
        uint256 before = tUSD.balanceOf(alice);
        uint256 repaid = mUSD.repayBorrow(10_000e6);
        assertEq(repaid, 500e6);
        assertEq(tUSD.balanceOf(alice), before - 500e6);
        assertEq(mUSD.borrowBalanceStored(alice), 0);
        vm.stopPrank();
    }

    function test_BorrowBeyondCollateralFactorReverts() public {
        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 10e18); // capacity $700
        vm.prank(alice);
        vm.expectRevert(Comptroller.InsufficientLiquidity.selector);
        mUSD.borrow(701e6);
    }

    function test_BorrowAutoEntersMarket() public {
        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 10e18);
        assertFalse(comptroller.checkMembership(alice, address(mUSD)));
        vm.prank(alice);
        mUSD.borrow(100e6);
        assertTrue(comptroller.checkMembership(alice, address(mUSD)));
    }

    function test_RedeemCollateralCausingShortfallReverts() public {
        _aliceCollateralAndBorrow(500e6);
        uint256 shares = mZKLTC.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(Comptroller.InsufficientLiquidity.selector);
        mZKLTC.redeem(shares);

        // Redeeming a small slice (1 zkLTC worth) keeps $630 capacity >= $500 debt.
        vm.prank(alice);
        mZKLTC.redeem(shares / 10);
    }

    function test_ExitMarketWithBorrowRevertsThenSucceedsAfterRepay() public {
        _aliceCollateralAndBorrow(100e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Comptroller.BorrowBalanceOutstanding.selector, address(mUSD), alice));
        comptroller.exitMarket(address(mUSD));

        vm.startPrank(alice);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.repayBorrow(type(uint256).max);
        comptroller.exitMarket(address(mUSD));
        assertFalse(comptroller.checkMembership(alice, address(mUSD)));
        vm.stopPrank();
    }

    function test_TransferSharesWithBorrowBlocked() public {
        _aliceCollateralAndBorrow(500e6);
        uint256 shares = mZKLTC.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(Comptroller.InsufficientLiquidity.selector);
        mZKLTC.transfer(bob, shares);

        // A small transfer that keeps her solvent succeeds.
        vm.prank(alice);
        mZKLTC.transfer(bob, shares / 10);
        assertGt(mZKLTC.balanceOf(bob), 0);
    }

    // -------------------------------------------------------------- interest
    function test_InterestAccrual() public {
        // Supplier adds 10,000 tUSD on top of the 500k seed; alice borrows 5,000.
        vm.prank(admin);
        tUSD.mint(supplier, 10_000e6);
        vm.startPrank(supplier);
        tUSD.approve(address(mUSD), 10_000e6);
        uint256 supplierShares = mUSD.mint(10_000e6);
        vm.stopPrank();

        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 100e18); // $10,000 collateral
        // Pool holds 510,000 tUSD (500k seed + 10k above); borrowing 5,000 => ~0.98% utilization.
        uint256 aprBefore = rateModel.getBorrowRatePerYear(510_000e6, 5_000e6, 0);
        vm.prank(alice);
        mUSD.borrow(5_000e6);

        uint256 rateBefore = mUSD.exchangeRateStored();
        vm.warp(block.timestamp + 365 days);
        mUSD.accrueInterest();

        uint256 debt = mUSD.borrowBalanceStored(alice);
        // One year of simple interest at the utilization-implied APR.
        uint256 expectedDebt = 5_000e6 + 5_000e6 * aprBefore / 1e18;
        assertApproxEqRel(debt, expectedDebt, 0.001e18);
        assertGt(mUSD.exchangeRateStored(), rateBefore);
        assertGt(mUSD.totalReserves(), 0);

        // Refresh stale oracle price, repay, then supplier redeems principal + 90% of interest.
        vm.prank(admin);
        oracle.setPrice(address(tUSD), PRICE_USD);
        vm.prank(admin);
        tUSD.mint(alice, 1_000e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.repayBorrow(type(uint256).max);
        vm.stopPrank();

        vm.prank(supplier);
        uint256 redeemed = mUSD.redeem(supplierShares);
        // Her 10k slice of the 510k pool earns its pro-rata share of interest (net of reserves).
        assertGt(redeemed, 10_000e6);
    }

    function test_RateModelCurve() public view {
        // 0% utilization => base 2%
        assertEq(rateModel.getBorrowRatePerYear(1000e18, 0, 0), 0.02e18);
        // 80% utilization (kink) => 2% + 18% * 0.8 = 16.4%
        assertEq(rateModel.getBorrowRatePerYear(200e18, 800e18, 0), 0.164e18);
        // 100% utilization => 16.4% + 400% * 0.2 = 96.4%
        assertEq(rateModel.getBorrowRatePerYear(0, 1000e18, 0), 0.964e18);
        // Supply rate at 50% util, 10% reserve factor: 11% * 0.5 * 0.9 = 4.95% per year.
        uint256 supplyPerSecond = rateModel.getSupplyRatePerSecond(500e18, 500e18, 0, 0.1e18);
        assertApproxEqRel(supplyPerSecond * 365 days, 0.0495e18, 0.001e18);
    }

    // -------------------------------------------------------------- liquidation
    function _liquidationSetup() internal {
        _aliceCollateralAndBorrow(650e6); // $650 debt vs $700 capacity
        vm.prank(admin);
        oracle.setPrice(address(wzkltc), 80e18); // collateral now $560 capacity => shortfall
        vm.prank(admin);
        tUSD.mint(liquidator, 10_000e6);
        vm.prank(liquidator);
        tUSD.approve(address(mUSD), type(uint256).max);
    }

    function test_Liquidation() public {
        _liquidationSetup();
        (, uint256 shortfall) = comptroller.getAccountLiquidity(alice);
        assertGt(shortfall, 0);

        uint256 aliceSharesBefore = mZKLTC.balanceOf(alice);
        vm.prank(liquidator);
        mUSD.liquidateBorrow(alice, 325e6, address(mZKLTC)); // 50% close factor

        assertEq(mUSD.borrowBalanceStored(alice), 325e6);
        uint256 seized = mZKLTC.balanceOf(liquidator);
        assertGt(seized, 0);
        assertEq(mZKLTC.balanceOf(alice), aliceSharesBefore - seized);

        // Seized value ~= 325 * 1.08 / 80 = 4.3875 zkLTC.
        uint256 seizedUnderlying = seized * mZKLTC.exchangeRateStored() / 1e18;
        assertApproxEqRel(seizedUnderlying, 4.3875e18, 0.001e18);

        // Alice is solvent again: collateral (10 - 4.3875) * 80 * 0.7 = $314.3 ... debt $325.
        // Still slightly short; a second liquidation can proceed. Assert shortfall shrank.
        (, uint256 shortfallAfter) = comptroller.getAccountLiquidity(alice);
        assertLt(shortfallAfter, shortfall);
    }

    function test_LiquidateHealthyReverts() public {
        _aliceCollateralAndBorrow(100e6);
        vm.prank(admin);
        tUSD.mint(liquidator, 1_000e6);
        vm.startPrank(liquidator);
        tUSD.approve(address(mUSD), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(Comptroller.NoShortfall.selector, alice));
        mUSD.liquidateBorrow(alice, 50e6, address(mZKLTC));
        vm.stopPrank();
    }

    function test_LiquidateAboveCloseFactorReverts() public {
        _liquidationSetup();
        vm.prank(liquidator);
        vm.expectRevert(
            abi.encodeWithSelector(Comptroller.RepayAmountTooLarge.selector, 326e6, 325e6)
        );
        mUSD.liquidateBorrow(alice, 326e6, address(mZKLTC));
    }

    function test_SeizeCappedAtCollateral() public {
        _aliceCollateralAndBorrow(650e6);
        vm.prank(admin);
        oracle.setPrice(address(wzkltc), 10e18); // collateral worth only $100 total
        vm.prank(admin);
        tUSD.mint(liquidator, 10_000e6);
        vm.startPrank(liquidator);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.liquidateBorrow(alice, 325e6, address(mZKLTC));
        vm.stopPrank();
        // Liquidator seized every share alice had (seize value $351 > $100 collateral value).
        assertEq(mZKLTC.balanceOf(alice), 0);
        assertGt(mZKLTC.balanceOf(liquidator), 0);
    }

    function test_LiquidationMixedDecimals() public {
        // Collateral: 1 tBTC (8 dec, $100k, CF 75% => $75k capacity). Borrow 50,000 tUSD (6 dec).
        vm.prank(admin);
        tBTC.mint(alice, 1e8);
        _supplyAndEnter(alice, mBTC, address(tBTC), 1e8);
        vm.prank(alice);
        mUSD.borrow(50_000e6);

        vm.prank(admin);
        oracle.setPrice(address(tBTC), 60_000e18); // capacity $45k < $50k debt
        vm.prank(admin);
        tUSD.mint(liquidator, 100_000e6);
        vm.startPrank(liquidator);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.liquidateBorrow(alice, 25_000e6, address(mBTC));
        vm.stopPrank();

        uint256 seizedUnderlying = mBTC.balanceOf(liquidator) * mBTC.exchangeRateStored() / 1e18;
        // 25,000 * 1.08 / 60,000 = 0.45 tBTC
        assertApproxEqRel(seizedUnderlying, 0.45e8, 0.001e18);
        assertEq(mUSD.borrowBalanceStored(alice), 25_000e6);
    }

    // -------------------------------------------------------------- caps & pauses
    function test_BorrowCap() public {
        vm.prank(admin);
        comptroller.setBorrowCap(address(mUSD), 1_000e6);

        _aliceCollateralAndBorrow(700e6);
        _supplyAndEnter(bob, mZKLTC, address(wzkltc), 10e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Comptroller.BorrowCapExceeded.selector, address(mUSD), 1_000e6));
        mUSD.borrow(400e6); // 700 + 400 > 1000 cap
    }

    function test_PauseMintAndBorrow() public {
        vm.prank(guardian);
        comptroller.setMintPaused(address(mUSD), true);

        vm.prank(admin);
        tUSD.mint(alice, 100e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), 100e6);
        vm.expectRevert(abi.encodeWithSelector(Comptroller.MintPaused.selector, address(mUSD)));
        mUSD.mint(100e6);
        vm.stopPrank();

        // Guardian cannot unpause.
        vm.prank(guardian);
        vm.expectRevert(Comptroller.OnlyAdminCanUnpause.selector);
        comptroller.setMintPaused(address(mUSD), false);

        vm.prank(admin);
        comptroller.setMintPaused(address(mUSD), false);
        vm.prank(alice);
        mUSD.mint(100e6);
    }

    function test_PauseSeizeBlocksLiquidation() public {
        _liquidationSetup();
        vm.prank(guardian);
        comptroller.setSeizePaused(true);
        vm.prank(liquidator);
        vm.expectRevert(Comptroller.SeizePaused.selector);
        mUSD.liquidateBorrow(alice, 325e6, address(mZKLTC));
        // Repay inside the failed liquidation was rolled back.
        assertEq(mUSD.borrowBalanceStored(alice), 650e6);
    }

    function test_PauseTransfer() public {
        vm.prank(admin);
        tUSD.mint(alice, 100e6);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), 100e6);
        uint256 shares = mUSD.mint(100e6);
        vm.stopPrank();

        vm.prank(guardian);
        comptroller.setTransferPaused(true);
        vm.prank(alice);
        vm.expectRevert(Comptroller.TransferPaused.selector);
        mUSD.transfer(bob, shares);
    }

    // -------------------------------------------------------------- oracle
    function test_OracleZeroPriceReverts() public {
        vm.prank(admin);
        vm.expectRevert(SimplePriceOracle.ZeroPrice.selector);
        oracle.setPrice(address(tUSD), 0);
    }

    function test_OracleStalePriceBlocksBorrowButNotRepay() public {
        _aliceCollateralAndBorrow(100e6);
        vm.warp(block.timestamp + 8 days); // beyond 7-day staleness

        vm.prank(alice);
        vm.expectRevert(); // PriceStale inside liquidity check
        mUSD.borrow(1e6);

        vm.startPrank(alice);
        tUSD.approve(address(mUSD), type(uint256).max);
        mUSD.repayBorrow(50e6); // repay path needs no price
        vm.stopPrank();
        assertLt(mUSD.borrowBalanceStored(alice), 100e6); // 50 repaid + 8 days interest
    }

    function test_DebtFreeRedeemWorksWithStaleOracle() public {
        // Alice supplies collateral and enters the market but never borrows.
        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 10e18);
        vm.warp(block.timestamp + 8 days); // oracle prices now stale

        uint256 shares = mZKLTC.balanceOf(alice);
        vm.prank(alice);
        uint256 redeemed = mZKLTC.redeem(shares); // must not revert despite stale prices
        assertApproxEqAbs(redeemed, 10e18, 1e12);

        vm.prank(alice);
        comptroller.exitMarket(address(mZKLTC)); // exit also works debt-free
        assertFalse(comptroller.checkMembership(alice, address(mZKLTC)));
    }

    function test_OraclePriceChangeAffectsLiquidity() public {
        _supplyAndEnter(alice, mZKLTC, address(wzkltc), 10e18);
        (uint256 liquidityBefore,) = comptroller.getAccountLiquidity(alice);
        assertEq(liquidityBefore, 700e18);

        vm.prank(admin);
        oracle.setPrice(address(wzkltc), 200e18);
        (uint256 liquidityAfter,) = comptroller.getAccountLiquidity(alice);
        assertEq(liquidityAfter, 1_400e18);
    }

    // -------------------------------------------------------------- security: inflation attack
    function test_FirstDepositorInflationAttackFails() public {
        // Fresh market with no prior supply.
        vm.startPrank(admin);
        Market fresh = new Market(address(tUSD), address(comptroller), address(rateModel), 0.1e18, "Fresh", "lmFRESH", admin);
        comptroller.supportMarket(address(fresh));
        tUSD.mint(alice, 200_000e6); // attacker
        tUSD.mint(bob, 10_000e6); // victim
        vm.stopPrank();

        // Attacker deposits 1 tUSD, then donates 100,000 tUSD straight to the market.
        vm.startPrank(alice);
        tUSD.approve(address(fresh), type(uint256).max);
        uint256 attackerShares = fresh.mint(1e6);
        tUSD.transfer(address(fresh), 100_000e6);
        vm.stopPrank();

        // Victim deposits 10,000 tUSD.
        vm.startPrank(bob);
        tUSD.approve(address(fresh), type(uint256).max);
        uint256 victimShares = fresh.mint(10_000e6);
        assertGt(victimShares, 0);
        uint256 victimOut = fresh.redeem(victimShares);
        vm.stopPrank();
        // Victim recovers essentially everything (virtual offset absorbs the attack).
        assertGe(victimOut, 9_990e6);

        // Attacker cannot profit: total recovered < total spent (101,000 tUSD).
        vm.prank(alice);
        uint256 attackerOut = fresh.redeem(attackerShares);
        assertLt(attackerOut, 101_000e6);
    }

    // -------------------------------------------------------------- admin & misc
    function test_AccessControl() public {
        vm.startPrank(alice);
        vm.expectRevert();
        comptroller.setCollateralFactor(address(mUSD), 0.5e18);
        vm.expectRevert();
        oracle.setPrice(address(tUSD), 2e18);
        vm.expectRevert();
        comptroller.supportMarket(address(mUSD));
        vm.expectRevert();
        mUSD.setReserveFactor(0.2e18);
        vm.stopPrank();
    }

    function test_ReserveFactorAndReduceReserves() public {
        _aliceCollateralAndBorrow(500e6);
        vm.warp(block.timestamp + 90 days);
        mUSD.accrueInterest();
        uint256 reserves = mUSD.totalReserves();
        assertGt(reserves, 0);

        vm.prank(admin);
        oracle.setPrice(address(tUSD), PRICE_USD);
        vm.prank(admin);
        mUSD.reduceReserves(reserves / 2);
        assertEq(mUSD.totalReserves(), reserves - reserves / 2);
        assertEq(tUSD.balanceOf(admin), reserves / 2);
    }

    function test_HealthFactor() public {
        _aliceCollateralAndBorrow(350e6); // $700 capacity / $350 debt = 2.0
        assertApproxEqRel(comptroller.healthFactor(alice), 2e18, 0.001e18);
        assertEq(comptroller.healthFactor(bob), type(uint256).max);
    }

    function test_WzkLTCWrapUnwrap() public {
        vm.deal(alice, 5e18);
        vm.startPrank(alice);
        wzkltc.deposit{value: 5e18}();
        assertEq(wzkltc.balanceOf(alice), 5e18);
        uint256 before = alice.balance;
        wzkltc.withdraw(2e18);
        assertEq(alice.balance, before + 2e18);
        assertEq(wzkltc.balanceOf(alice), 3e18);
        vm.stopPrank();
    }

    function testFuzz_SupplyRedeemRoundTrip(uint256 amount) public {
        amount = bound(amount, 1e6, 400_000e6);
        vm.prank(admin);
        tUSD.mint(alice, amount);
        vm.startPrank(alice);
        tUSD.approve(address(mUSD), amount);
        uint256 shares = mUSD.mint(amount);
        uint256 out = mUSD.redeem(shares);
        vm.stopPrank();
        // Round trip never creates value and loses at most dust (virtual-offset rounding).
        assertLe(out, amount);
        assertGe(out, amount - amount / 1_000_000 - 2);
    }
}
