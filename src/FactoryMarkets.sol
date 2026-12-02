// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Market} from "./Market.sol";
import {TestToken} from "./TestToken.sol";
import {WzkLTC} from "./WzkLTC.sol";
import {FactoryCore} from "./FactoryCore.sol";

/// @title FactoryMarkets
/// @notice One-shot deployer (step 2 of 2) for the LitVM testnet lending protocol.
/// @dev Deploys WzkLTC, the three test tokens and the four markets (market admin is
///      the deployer from birth), pre-mints the seed liquidity and approves the
///      markets. Seeding itself must wait until FactoryCore lists the markets
///      (Comptroller.mintAllowed reverts for unlisted markets), so `seed()` is
///      callable only by FactoryCore inside its configureAndSeed() call. Seed
///      shares are transferred to the deployer; test-token ownership is handed
///      over (Ownable2Step — accepting it is optional, the faucet is public).
///      Send the zkLTC seed as msg.value (e.g. 5 zkLTC); it is recoverable by
///      redeeming the seed shares. Testnet only.
contract FactoryMarkets {
    uint256 internal constant RESERVE_FACTOR = 0.1e18;

    uint256 internal constant SEED_TUSD = 100_000e6;
    uint256 internal constant SEED_TETH = 50e18;
    uint256 internal constant SEED_TBTC = 5e8;

    address public immutable deployer;
    FactoryCore public immutable core;
    WzkLTC public immutable wzkltc;
    TestToken public immutable tUSD;
    TestToken public immutable tETH;
    TestToken public immutable tBTC;
    Market public immutable mZKLTC;
    Market public immutable mUSD;
    Market public immutable mETH;
    Market public immutable mBTC;
    bool public seeded;

    error NotCore();
    error AlreadySeeded();
    error ApproveFailed();
    error SeedMintFailed();
    error SeedTransferFailed();

    constructor(FactoryCore core_) payable {
        deployer = msg.sender;
        core = core_;
        address comptroller_ = address(core_.comptroller());
        address rateModel_ = address(core_.rateModel());

        wzkltc = new WzkLTC();
        tUSD = new TestToken("Test USD", "tUSD", 6, 10_000e6, 1 hours, address(this));
        tETH = new TestToken("Test Ether", "tETH", 18, 10e18, 1 hours, address(this));
        tBTC = new TestToken("Test Bitcoin", "tBTC", 8, 1e8, 1 hours, address(this));

        mZKLTC = new Market(address(wzkltc), comptroller_, rateModel_, RESERVE_FACTOR, "Lending zkLTC", "lmZKLTC", msg.sender);
        mUSD = new Market(address(tUSD), comptroller_, rateModel_, RESERVE_FACTOR, "Lending tUSD", "lmUSD", msg.sender);
        mETH = new Market(address(tETH), comptroller_, rateModel_, RESERVE_FACTOR, "Lending tETH", "lmETH", msg.sender);
        mBTC = new Market(address(tBTC), comptroller_, rateModel_, RESERVE_FACTOR, "Lending tBTC", "lmBTC", msg.sender);

        tUSD.mint(address(this), SEED_TUSD);
        if (!tUSD.approve(address(mUSD), SEED_TUSD)) revert ApproveFailed();
        tETH.mint(address(this), SEED_TETH);
        if (!tETH.approve(address(mETH), SEED_TETH)) revert ApproveFailed();
        tBTC.mint(address(this), SEED_TBTC);
        if (!tBTC.approve(address(mBTC), SEED_TBTC)) revert ApproveFailed();

        if (msg.value > 0) {
            wzkltc.deposit{value: msg.value}();
            if (!wzkltc.approve(address(mZKLTC), msg.value)) revert ApproveFailed();
        }
    }

    /// @notice Supply the pre-minted seed liquidity and hand the shares to the deployer.
    /// @dev Callable once, only by FactoryCore, after the markets are listed.
    function seed() external {
        if (msg.sender != address(core)) revert NotCore();
        if (seeded) revert AlreadySeeded();
        seeded = true;

        _seedMarket(mUSD, SEED_TUSD);
        _seedMarket(mETH, SEED_TETH);
        _seedMarket(mBTC, SEED_TBTC);

        uint256 wrapped = wzkltc.balanceOf(address(this));
        if (wrapped > 0) {
            _seedMarket(mZKLTC, wrapped);
        }

        tUSD.transferOwnership(deployer);
        tETH.transferOwnership(deployer);
        tBTC.transferOwnership(deployer);
    }

    /// @dev Mint seed shares and forward them to the deployer, checking every return.
    function _seedMarket(Market market, uint256 amount) internal {
        uint256 minted = market.mint(amount);
        if (!(minted > 0)) revert SeedMintFailed();
        if (!market.transfer(deployer, market.balanceOf(address(this)))) revert SeedTransferFailed();
    }
}
