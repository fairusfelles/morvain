// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {Comptroller} from "../src/Comptroller.sol";
import {Market} from "../src/Market.sol";
import {JumpRateModel} from "../src/JumpRateModel.sol";
import {SimplePriceOracle} from "../src/SimplePriceOracle.sol";
import {WzkLTC} from "../src/WzkLTC.sol";
import {TestToken} from "../src/TestToken.sol";

/// @notice Deploys the full lending protocol to LitVM testnet (LiteForge, chain ID 4441).
/// @dev Run with a keystore account so the deployer key never appears in plaintext:
///      forge script script/Deploy.s.sol --rpc-url https://rpc.testnet.liteforge.zeeve.net/ \
///        --account deployer --sender <DEPLOYER_ADDRESS> --broadcast
///      Optional env vars:
///        PAUSE_GUARDIAN   address (default: deployer)
///        SEED_LIQUIDITY   "true" to seed initial market liquidity from the deployer (default: true)
///        SEED_ZKLTC       native zkLTC (wei) to wrap+supply into the zkLTC market (default: 5e18)
contract Deploy is Script {
    // Rate model: 2% base, 18% multiplier, 400% jump, 80% kink.
    uint256 internal constant BASE_RATE = 0.02e18;
    uint256 internal constant MULTIPLIER = 0.18e18;
    uint256 internal constant JUMP_MULTIPLIER = 4e18;
    uint256 internal constant KINK = 0.8e18;

    uint256 internal constant RESERVE_FACTOR = 0.1e18;

    // Testnet starting prices (USD, 1e18-scaled). Update to near-market values at deploy time.
    uint256 internal constant PRICE_ZKLTC = 100e18;
    uint256 internal constant PRICE_USD = 1e18;
    uint256 internal constant PRICE_ETH = 3_000e18;
    uint256 internal constant PRICE_BTC = 100_000e18;

    struct Deployment {
        SimplePriceOracle oracle;
        JumpRateModel rateModel;
        Comptroller comptroller;
        WzkLTC wzkltc;
        TestToken tUSD;
        TestToken tETH;
        TestToken tBTC;
        Market mZKLTC;
        Market mUSD;
        Market mETH;
        Market mBTC;
    }

    function run() external {
        address deployer = msg.sender;
        address pauseGuardian = vm.envOr("PAUSE_GUARDIAN", deployer);
        bool seedLiquidity = vm.envOr("SEED_LIQUIDITY", true);
        uint256 seedZkltc = vm.envOr("SEED_ZKLTC", uint256(5e18));

        vm.startBroadcast();
        Deployment memory d = _deployCore(deployer, pauseGuardian);
        _deployTokens(d, deployer);
        _setPrices(d);
        _deployMarkets(d, deployer);
        _configureMarkets(d);
        if (seedLiquidity) _seedLiquidity(d, deployer, seedZkltc);
        vm.stopBroadcast();

        _log(deployer, pauseGuardian, d);
    }

    function _deployCore(address deployer, address pauseGuardian) internal returns (Deployment memory d) {
        d.oracle = new SimplePriceOracle(deployer, 7 days);
        d.rateModel = new JumpRateModel(BASE_RATE, MULTIPLIER, JUMP_MULTIPLIER, KINK);
        d.comptroller = new Comptroller(deployer, address(d.oracle));
        d.comptroller.setPauseGuardian(pauseGuardian);
    }

    function _deployTokens(Deployment memory d, address deployer) internal {
        d.wzkltc = new WzkLTC();
        d.tUSD = new TestToken("Test USD", "tUSD", 6, 10_000e6, 1 hours, deployer);
        d.tETH = new TestToken("Test Ether", "tETH", 18, 10e18, 1 hours, deployer);
        d.tBTC = new TestToken("Test Bitcoin", "tBTC", 8, 1e8, 1 hours, deployer);
    }

    function _setPrices(Deployment memory d) internal {
        d.oracle.setPrice(address(d.wzkltc), PRICE_ZKLTC);
        d.oracle.setPrice(address(d.tUSD), PRICE_USD);
        d.oracle.setPrice(address(d.tETH), PRICE_ETH);
        d.oracle.setPrice(address(d.tBTC), PRICE_BTC);
    }

    function _deployMarkets(Deployment memory d, address deployer) internal {
        d.mZKLTC = _newMarket(d, address(d.wzkltc), "Lending zkLTC", "lmZKLTC", deployer);
        d.mUSD = _newMarket(d, address(d.tUSD), "Lending tUSD", "lmUSD", deployer);
        d.mETH = _newMarket(d, address(d.tETH), "Lending tETH", "lmETH", deployer);
        d.mBTC = _newMarket(d, address(d.tBTC), "Lending tBTC", "lmBTC", deployer);
    }

    function _newMarket(Deployment memory d, address underlying, string memory name, string memory symbol, address deployer)
        internal
        returns (Market)
    {
        return new Market(underlying, address(d.comptroller), address(d.rateModel), RESERVE_FACTOR, name, symbol, deployer);
    }

    function _configureMarkets(Deployment memory d) internal {
        d.comptroller.supportMarket(address(d.mZKLTC));
        d.comptroller.supportMarket(address(d.mUSD));
        d.comptroller.supportMarket(address(d.mETH));
        d.comptroller.supportMarket(address(d.mBTC));

        d.comptroller.setCollateralFactor(address(d.mZKLTC), 0.7e18);
        d.comptroller.setCollateralFactor(address(d.mUSD), 0.85e18);
        d.comptroller.setCollateralFactor(address(d.mETH), 0.75e18);
        d.comptroller.setCollateralFactor(address(d.mBTC), 0.75e18);

        d.comptroller.setBorrowCap(address(d.mZKLTC), 50_000e18);
        d.comptroller.setBorrowCap(address(d.mUSD), 1_000_000e6);
        d.comptroller.setBorrowCap(address(d.mETH), 1_000e18);
        d.comptroller.setBorrowCap(address(d.mBTC), 100e8);
    }

    function _seedLiquidity(Deployment memory d, address deployer, uint256 seedZkltc) internal {
        d.tUSD.mint(deployer, 100_000e6);
        d.tUSD.approve(address(d.mUSD), 100_000e6);
        d.mUSD.mint(100_000e6);

        d.tETH.mint(deployer, 50e18);
        d.tETH.approve(address(d.mETH), 50e18);
        d.mETH.mint(50e18);

        d.tBTC.mint(deployer, 5e8);
        d.tBTC.approve(address(d.mBTC), 5e8);
        d.mBTC.mint(5e8);

        if (seedZkltc > 0 && deployer.balance >= seedZkltc) {
            d.wzkltc.deposit{value: seedZkltc}();
            d.wzkltc.approve(address(d.mZKLTC), seedZkltc);
            d.mZKLTC.mint(seedZkltc);
        }
    }

    function _log(address deployer, address pauseGuardian, Deployment memory d) internal view {
        console2.log("=== LendingProtocol deployment (branding TBD) ===");
        console2.log("Chain ID:            ", block.chainid);
        console2.log("Deployer/admin:      ", deployer);
        console2.log("Pause guardian:      ", pauseGuardian);
        console2.log("SimplePriceOracle:   ", address(d.oracle));
        console2.log("JumpRateModel:       ", address(d.rateModel));
        console2.log("Comptroller:         ", address(d.comptroller));
        console2.log("WzkLTC:              ", address(d.wzkltc));
        console2.log("tUSD:                ", address(d.tUSD));
        console2.log("tETH:                ", address(d.tETH));
        console2.log("tBTC:                ", address(d.tBTC));
        console2.log("Market zkLTC (mZKLTC):", address(d.mZKLTC));
        console2.log("Market tUSD (mUSD):  ", address(d.mUSD));
        console2.log("Market tETH (mETH):  ", address(d.mETH));
        console2.log("Market tBTC (mBTC):  ", address(d.mBTC));
        console2.log("Save these addresses for the UI and the LiteForge directory submission.");
    }
}
