// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Comptroller} from "./Comptroller.sol";
import {JumpRateModel} from "./JumpRateModel.sol";
import {SimplePriceOracle} from "./SimplePriceOracle.sol";
import {FactoryMarkets} from "./FactoryMarkets.sol";

/// @title FactoryCore
/// @notice One-shot deployer (step 1 of 2) for the LitVM testnet lending protocol.
/// @dev Deploys the oracle, rate model and comptroller, then — in one later call from
///      the deployer — configures prices/markets, triggers liquidity seeding in
///      FactoryMarkets, and hands ownership to the deployer (Ownable2Step: the
///      deployer then calls acceptOwnership() on the comptroller and the oracle).
///      This factory holds ownership only between deployment and handover, exposes
///      no other privileged function, and is inert afterwards. Testnet only.
contract FactoryCore {
    // Rate model: 2% base, 18% multiplier, 400% jump, 80% kink (matches Deploy.s.sol).
    uint256 internal constant BASE_RATE = 0.02e18;
    uint256 internal constant MULTIPLIER = 0.18e18;
    uint256 internal constant JUMP_MULTIPLIER = 4e18;
    uint256 internal constant KINK = 0.8e18;

    // Testnet starting prices (USD, 1e18-scaled; matches Deploy.s.sol).
    uint256 internal constant PRICE_ZKLTC = 100e18;
    uint256 internal constant PRICE_USD = 1e18;
    uint256 internal constant PRICE_ETH = 3_000e18;
    uint256 internal constant PRICE_BTC = 100_000e18;

    address public immutable deployer;
    SimplePriceOracle public immutable oracle;
    JumpRateModel public immutable rateModel;
    Comptroller public immutable comptroller;
    bool public configured;

    error NotDeployer();
    error AlreadyConfigured();

    constructor() {
        deployer = msg.sender;
        oracle = new SimplePriceOracle(address(this), 7 days);
        rateModel = new JumpRateModel(BASE_RATE, MULTIPLIER, JUMP_MULTIPLIER, KINK);
        comptroller = new Comptroller(address(this), address(oracle));
        comptroller.setPauseGuardian(msg.sender);
    }

    /// @notice Configure prices and markets, seed liquidity, hand over ownership.
    /// @dev Callable once, only by the deployer. After this call the deployer must
    ///      call acceptOwnership() on the comptroller and the oracle (2 wallet taps).
    function configureAndSeed(FactoryMarkets marketsFactory) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (configured) revert AlreadyConfigured();
        configured = true;

        oracle.setPrice(address(marketsFactory.wzkltc()), PRICE_ZKLTC);
        oracle.setPrice(address(marketsFactory.tUSD()), PRICE_USD);
        oracle.setPrice(address(marketsFactory.tETH()), PRICE_ETH);
        oracle.setPrice(address(marketsFactory.tBTC()), PRICE_BTC);

        comptroller.supportMarket(address(marketsFactory.mZKLTC()));
        comptroller.supportMarket(address(marketsFactory.mUSD()));
        comptroller.supportMarket(address(marketsFactory.mETH()));
        comptroller.supportMarket(address(marketsFactory.mBTC()));

        comptroller.setCollateralFactor(address(marketsFactory.mZKLTC()), 0.7e18);
        comptroller.setCollateralFactor(address(marketsFactory.mUSD()), 0.85e18);
        comptroller.setCollateralFactor(address(marketsFactory.mETH()), 0.75e18);
        comptroller.setCollateralFactor(address(marketsFactory.mBTC()), 0.75e18);

        comptroller.setBorrowCap(address(marketsFactory.mZKLTC()), 50_000e18);
        comptroller.setBorrowCap(address(marketsFactory.mUSD()), 1_000_000e6);
        comptroller.setBorrowCap(address(marketsFactory.mETH()), 1_000e18);
        comptroller.setBorrowCap(address(marketsFactory.mBTC()), 100e8);

        marketsFactory.seed();

        comptroller.transferOwnership(deployer);
        oracle.transferOwnership(deployer);
    }
}
