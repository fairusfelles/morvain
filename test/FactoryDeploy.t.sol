// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FactoryCore} from "../src/FactoryCore.sol";
import {FactoryMarkets} from "../src/FactoryMarkets.sol";
import {Comptroller} from "../src/Comptroller.sol";
import {Market} from "../src/Market.sol";
import {SimplePriceOracle} from "../src/SimplePriceOracle.sol";

/// @notice Simulates the exact 5-signature phone-wallet deploy flow:
///         1) deploy FactoryCore, 2) deploy FactoryMarkets (5 zkLTC seed),
///         3) configureAndSeed, 4) accept comptroller, 5) accept oracle.
///         Then smoke-tests supply/borrow/repay with a second account.
contract FactoryDeployTest is Test {
    address internal deployer = makeAddr("deployer");
    address internal alice = makeAddr("alice");

    FactoryCore internal core;
    FactoryMarkets internal marketsF;

    function setUp() public {
        vm.deal(deployer, 100 ether);

        vm.startPrank(deployer);
        core = new FactoryCore(); // signature 1
        marketsF = new FactoryMarkets{value: 5 ether}(core); // signature 2
        core.configureAndSeed(marketsF); // signature 3
        core.comptroller().acceptOwnership(); // signature 4
        core.oracle().acceptOwnership(); // signature 5
        vm.stopPrank();
    }

    function test_OwnershipLandsWithDeployer() public view {
        assertEq(core.comptroller().owner(), deployer);
        assertEq(core.oracle().owner(), deployer);
        assertEq(marketsF.mUSD().owner(), deployer);
        assertEq(core.comptroller().pauseGuardian(), deployer);
    }

    function test_MarketsListedAndConfigured() public view {
        Comptroller comp = core.comptroller();
        assertEq(comp.getAllMarkets().length, 4);
        (bool listed, uint256 cf, uint256 cap, uint8 dec) = comp.markets(address(marketsF.mUSD()));
        assertTrue(listed);
        assertEq(cf, 0.85e18);
        assertEq(cap, 1_000_000e6);
        assertEq(dec, 6);
        (, uint256 cfZ,,) = comp.markets(address(marketsF.mZKLTC()));
        assertEq(cfZ, 0.7e18);
    }

    function test_SeedLiquidityAndShares() public view {
        assertEq(marketsF.mUSD().getCashPrior(), 100_000e6);
        assertEq(marketsF.mETH().getCashPrior(), 50e18);
        assertEq(marketsF.mBTC().getCashPrior(), 5e8);
        assertEq(marketsF.mZKLTC().getCashPrior(), 5e18);
        // Seed shares belong to the deployer, not the factory.
        assertGt(marketsF.mUSD().balanceOf(deployer), 0);
        assertEq(marketsF.mUSD().balanceOf(address(marketsF)), 0);
        assertGt(marketsF.mZKLTC().balanceOf(deployer), 0);
    }

    function test_PricesLive() public view {
        SimplePriceOracle oracle = core.oracle();
        assertEq(oracle.getUnderlyingPrice(address(marketsF.mUSD())), 1e18);
        assertEq(oracle.getUnderlyingPrice(address(marketsF.mZKLTC())), 413e17);
        assertEq(oracle.getUnderlyingPrice(address(marketsF.mETH())), 1_371e18);
        assertEq(oracle.getUnderlyingPrice(address(marketsF.mBTC())), 43_952e18);
    }

    function test_ConfigureOnlyOnceAndOnlyDeployer() public {
        vm.prank(deployer);
        vm.expectRevert(FactoryCore.AlreadyConfigured.selector);
        core.configureAndSeed(marketsF);

        vm.prank(alice);
        vm.expectRevert(FactoryMarkets.NotCore.selector);
        marketsF.seed();
    }

    function test_SmokeSupplyBorrowRepay() public {
        Market mUSD = marketsF.mUSD();
        Market mZKLTC = marketsF.mZKLTC();

        // Alice wraps 10 zkLTC, supplies it, borrows tUSD against it, repays.
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        marketsF.wzkltc().deposit{value: 10 ether}();
        marketsF.wzkltc().approve(address(mZKLTC), 10 ether);
        mZKLTC.mint(10 ether);

        address[] memory enter = new address[](1);
        enter[0] = address(mZKLTC);
        core.comptroller().enterMarkets(enter);

        // 10 zkLTC * $100 * 70% CF = $700 borrowing power; borrow 100 tUSD.
        mUSD.borrow(100e6);
        assertEq(marketsF.tUSD().balanceOf(alice), 100e6);

        marketsF.tUSD().approve(address(mUSD), 100e6);
        mUSD.repayBorrow(100e6);
        assertEq(mUSD.borrowBalanceStored(alice), 0);
        vm.stopPrank();
    }

    function test_FactorySizesUnderEip170() public view {
        assertLt(address(core).code.length, 24_576);
        assertLt(address(marketsF).code.length, 24_576);
    }
}
