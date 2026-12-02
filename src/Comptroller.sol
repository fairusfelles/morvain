// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IComptroller} from "./interfaces/IComptroller.sol";
import {IMarket} from "./interfaces/IMarket.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title Comptroller
/// @notice Risk engine for the lending protocol (Compound-style).
/// @dev Tracks listed markets, per-market collateral factors and borrow caps, account
///      market membership, and global liquidation parameters. Markets call the
///      `*Allowed` hooks before every state-changing action; hooks revert when an action
///      would leave an account undercollateralized or violates a pause/cap.
///      All USD values are 1e18-scaled. Prices come from the configured oracle and are
///      USD per whole underlying token (1e18-scaled); the oracle fails closed on
///      missing/stale prices, which pauses borrows and liquidations but never repays.
contract Comptroller is IComptroller, Ownable2Step, ReentrancyGuard {
    uint256 internal constant MANTISSA = 1e18;

    /// @notice Hard cap for any collateral factor (90%).
    uint256 public constant COLLATERAL_FACTOR_MAX = 0.9e18;
    /// @notice Close factor bounds (5% .. 90%).
    uint256 public constant CLOSE_FACTOR_MIN = 0.05e18;
    uint256 public constant CLOSE_FACTOR_MAX = 0.9e18;
    /// @notice Liquidation incentive bounds (1.00x .. 1.50x).
    uint256 public constant LIQUIDATION_INCENTIVE_MIN = 1e18;
    uint256 public constant LIQUIDATION_INCENTIVE_MAX = 1.5e18;

    struct MarketInfo {
        bool isListed;
        uint256 collateralFactorMantissa;
        uint256 borrowCap; // raw underlying units; 0 = unlimited
        uint8 underlyingDecimals;
    }

    IPriceOracle public oracle;
    address public pauseGuardian;

    /// @notice Fraction of a borrow that may be repaid in one liquidation (1e18-scaled).
    uint256 public closeFactorMantissa;
    /// @notice Seize bonus multiplier for liquidators (1e18-scaled, e.g. 1.08e18 = +8%).
    uint256 public liquidationIncentiveMantissa;

    mapping(address market => MarketInfo) public markets;
    address[] public allMarkets;

    mapping(address account => address[]) internal _accountAssets;
    mapping(address account => mapping(address market => bool)) public accountMembership;

    mapping(address market => bool) public mintGuardianPaused;
    mapping(address market => bool) public borrowGuardianPaused;
    bool public transferGuardianPaused;
    bool public seizeGuardianPaused;

    // ------------------------------------------------------------------ events
    event MarketListed(address indexed market);
    event MarketEntered(address indexed market, address indexed account);
    event MarketExited(address indexed market, address indexed account);
    event NewCollateralFactor(address indexed market, uint256 oldCollateralFactor, uint256 newCollateralFactor);
    event NewBorrowCap(address indexed market, uint256 oldBorrowCap, uint256 newBorrowCap);
    event NewCloseFactor(uint256 oldCloseFactor, uint256 newCloseFactor);
    event NewLiquidationIncentive(uint256 oldLiquidationIncentive, uint256 newLiquidationIncentive);
    event NewPriceOracle(address indexed oldOracle, address indexed newOracle);
    event NewPauseGuardian(address indexed oldPauseGuardian, address indexed newPauseGuardian);
    event ActionPaused(string action, address indexed market, bool paused);

    // ------------------------------------------------------------------ errors
    error ZeroAddress();
    error MarketNotListed(address market);
    error MarketAlreadyListed(address market);
    error CollateralFactorTooHigh(uint256 collateralFactor);
    error CloseFactorOutOfBounds(uint256 closeFactor);
    error LiquidationIncentiveOutOfBounds(uint256 liquidationIncentive);
    error MintPaused(address market);
    error BorrowPaused(address market);
    error TransferPaused();
    error SeizePaused();
    error NotPauseGuardianOrAdmin();
    error OnlyAdminCanUnpause();
    error InsufficientLiquidity();
    error BorrowCapExceeded(address market, uint256 cap);
    error NotInMarket(address market, address account);
    error BorrowBalanceOutstanding(address market, address account);
    error NoShortfall(address borrower);
    error RepayAmountTooLarge(uint256 repayAmount, uint256 maxRepayAmount);
    error ZeroAmount();
    error SelfLiquidation();
    error InvalidPrice(address market);

    constructor(address admin_, address oracle_) Ownable(admin_) {
        if (admin_ == address(0) || oracle_ == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(oracle_);
        closeFactorMantissa = 0.5e18;
        liquidationIncentiveMantissa = 1.08e18;
        emit NewPriceOracle(address(0), oracle_);
    }

    // ------------------------------------------------------------------ admin
    /// @notice List a market so it can be used for supply/borrow. Collateral factor starts at 0.
    function supportMarket(address market) external onlyOwner {
        if (market == address(0)) revert ZeroAddress();
        if (markets[market].isListed) revert MarketAlreadyListed(market);
        uint8 underlyingDecimals = IERC20Metadata(IMarket(market).underlying()).decimals();
        markets[market] = MarketInfo({
            isListed: true, collateralFactorMantissa: 0, borrowCap: 0, underlyingDecimals: underlyingDecimals
        });
        allMarkets.push(market);
        emit MarketListed(market);
    }

    function setCollateralFactor(address market, uint256 newCollateralFactorMantissa) external onlyOwner {
        MarketInfo storage info = _listedMarket(market);
        if (newCollateralFactorMantissa > COLLATERAL_FACTOR_MAX) {
            revert CollateralFactorTooHigh(newCollateralFactorMantissa);
        }
        // A nonzero collateral factor requires a live price so collateral is never valued blind.
        if (newCollateralFactorMantissa != 0) {
            uint256 price = oracle.getUnderlyingPrice(market);
            if (price == 0) revert InvalidPrice(market); // unreachable: oracle reverts on zero
        }
        emit NewCollateralFactor(market, info.collateralFactorMantissa, newCollateralFactorMantissa);
        info.collateralFactorMantissa = newCollateralFactorMantissa;
    }

    function setBorrowCap(address market, uint256 newBorrowCap) external onlyOwner {
        MarketInfo storage info = _listedMarket(market);
        emit NewBorrowCap(market, info.borrowCap, newBorrowCap);
        info.borrowCap = newBorrowCap;
    }

    function setCloseFactor(uint256 newCloseFactorMantissa) external onlyOwner {
        if (newCloseFactorMantissa < CLOSE_FACTOR_MIN || newCloseFactorMantissa > CLOSE_FACTOR_MAX) {
            revert CloseFactorOutOfBounds(newCloseFactorMantissa);
        }
        emit NewCloseFactor(closeFactorMantissa, newCloseFactorMantissa);
        closeFactorMantissa = newCloseFactorMantissa;
    }

    function setLiquidationIncentive(uint256 newLiquidationIncentiveMantissa) external onlyOwner {
        if (
            newLiquidationIncentiveMantissa < LIQUIDATION_INCENTIVE_MIN
                || newLiquidationIncentiveMantissa > LIQUIDATION_INCENTIVE_MAX
        ) {
            revert LiquidationIncentiveOutOfBounds(newLiquidationIncentiveMantissa);
        }
        emit NewLiquidationIncentive(liquidationIncentiveMantissa, newLiquidationIncentiveMantissa);
        liquidationIncentiveMantissa = newLiquidationIncentiveMantissa;
    }

    function setPriceOracle(address newOracle) external onlyOwner {
        if (newOracle == address(0)) revert ZeroAddress();
        emit NewPriceOracle(address(oracle), newOracle);
        oracle = IPriceOracle(newOracle);
    }

    function setPauseGuardian(address newPauseGuardian) external onlyOwner {
        emit NewPauseGuardian(pauseGuardian, newPauseGuardian);
        pauseGuardian = newPauseGuardian;
    }

    // ------------------------------------------------------------------ pauses
    // Pause guardian (or admin) may pause; only the admin may unpause. Repays are never pausable.
    function setMintPaused(address market, bool paused) external {
        _checkPauseAuthority(paused);
        _listedMarket(market);
        mintGuardianPaused[market] = paused;
        emit ActionPaused("Mint", market, paused);
    }

    function setBorrowPaused(address market, bool paused) external {
        _checkPauseAuthority(paused);
        _listedMarket(market);
        borrowGuardianPaused[market] = paused;
        emit ActionPaused("Borrow", market, paused);
    }

    function setTransferPaused(bool paused) external {
        _checkPauseAuthority(paused);
        transferGuardianPaused = paused;
        emit ActionPaused("Transfer", address(0), paused);
    }

    function setSeizePaused(bool paused) external {
        _checkPauseAuthority(paused);
        seizeGuardianPaused = paused;
        emit ActionPaused("Seize", address(0), paused);
    }

    function _checkPauseAuthority(bool paused) internal view {
        bool isAdmin = msg.sender == owner();
        if (paused) {
            if (!isAdmin && msg.sender != pauseGuardian) revert NotPauseGuardianOrAdmin();
        } else if (!isAdmin) {
            revert OnlyAdminCanUnpause();
        }
    }

    // ------------------------------------------------------------------ membership
    /// @notice Enter markets so supplied balances count as collateral.
    function enterMarkets(address[] calldata marketsToEnter) external nonReentrant returns (uint256 enteredCount) {
        for (uint256 i = 0; i < marketsToEnter.length; ++i) {
            address market = marketsToEnter[i];
            if (!markets[market].isListed) revert MarketNotListed(market);
            if (!accountMembership[msg.sender][market]) {
                accountMembership[msg.sender][market] = true;
                _accountAssets[msg.sender].push(market);
                emit MarketEntered(market, msg.sender);
                ++enteredCount;
            }
        }
    }

    /// @notice Exit a market. Requires zero borrow balance in that market and no resulting shortfall.
    function exitMarket(address market) external nonReentrant {
        if (!accountMembership[msg.sender][market]) revert NotInMarket(market, msg.sender);
        IMarket(market).accrueInterest();
        if (IMarket(market).borrowBalanceStored(msg.sender) != 0) {
            revert BorrowBalanceOutstanding(market, msg.sender);
        }
        // Debt-free accounts cannot have a shortfall; skip price-dependent checks so a
        // stale oracle can never trap a debt-free user's exit.
        if (_hasAnyBorrow(msg.sender)) {
            uint256 sharesHeld = IMarket(market).balanceOf(msg.sender);
            (, uint256 shortfall) = _hypotheticalLiquidity(msg.sender, market, sharesHeld, 0);
            if (shortfall != 0) revert InsufficientLiquidity();
        }

        accountMembership[msg.sender][market] = false;
        address[] storage assets = _accountAssets[msg.sender];
        for (uint256 i = 0; i < assets.length; ++i) {
            if (assets[i] == market) {
                assets[i] = assets[assets.length - 1];
                assets.pop();
                break;
            }
        }
        emit MarketExited(market, msg.sender);
    }

    // ------------------------------------------------------------------ views
    function isMarket(address market) external view returns (bool) {
        return markets[market].isListed;
    }

    function getAllMarkets() external view returns (address[] memory) {
        return allMarkets;
    }

    function getAssetsIn(address account) external view returns (address[] memory) {
        return _accountAssets[account];
    }

    function checkMembership(address account, address market) external view returns (bool) {
        return accountMembership[account][market];
    }

    /// @notice Account liquidity and shortfall in USD (1e18-scaled), using stored market state.
    function getAccountLiquidity(address account) external view returns (uint256 liquidity, uint256 shortfall) {
        return _hypotheticalLiquidity(account, address(0), 0, 0);
    }

    /// @notice Collateral value and borrow value in USD (1e18-scaled), using stored market state.
    function getAccountValues(address account) external view returns (uint256 collateralUSD, uint256 borrowUSD) {
        return _accountValues(account, address(0), 0, 0);
    }

    /// @notice Health factor = collateralUSD / borrowUSD (1e18-scaled). Returns max uint when debt-free.
    function healthFactor(address account) external view returns (uint256) {
        (uint256 collateralUSD, uint256 borrowUSD) = _accountValues(account, address(0), 0, 0);
        if (borrowUSD == 0) return type(uint256).max;
        return Math.mulDiv(collateralUSD, MANTISSA, borrowUSD);
    }

    /// @notice USD value (1e18-scaled) of `underlyingAmount` raw units of the market's underlying.
    function underlyingValueUSD(address market, uint256 underlyingAmount) public view returns (uint256) {
        MarketInfo memory info = markets[market];
        if (!info.isListed) revert MarketNotListed(market);
        uint256 price = oracle.getUnderlyingPrice(market);
        return Math.mulDiv(underlyingAmount, price, 10 ** uint256(info.underlyingDecimals));
    }

    // ------------------------------------------------------------------ hooks
    function mintAllowed(address market, address, uint256) external view {
        if (!markets[market].isListed) revert MarketNotListed(market);
        if (mintGuardianPaused[market]) revert MintPaused(market);
    }

    function redeemAllowed(address market, address redeemer, uint256 redeemTokens) external nonReentrant {
        if (!markets[market].isListed) revert MarketNotListed(market);
        if (!accountMembership[redeemer][market]) return; // not collateral: free to redeem
        _accrueAccountMarkets(redeemer);
        if (!_hasAnyBorrow(redeemer)) return; // debt-free: no shortfall possible, no prices needed
        (, uint256 shortfall) = _hypotheticalLiquidity(redeemer, market, redeemTokens, 0);
        if (shortfall != 0) revert InsufficientLiquidity();
    }

    function borrowAllowed(address market, address borrower, uint256 borrowAmount) external nonReentrant {
        MarketInfo memory info = markets[market];
        if (!info.isListed) revert MarketNotListed(market);
        if (borrowGuardianPaused[market]) revert BorrowPaused(market);
        if (borrowAmount == 0) revert ZeroAmount();

        // Auto-enter the borrowed market (Compound behavior) so the debt is tracked.
        if (!accountMembership[borrower][market]) {
            accountMembership[borrower][market] = true;
            _accountAssets[borrower].push(market);
            emit MarketEntered(market, borrower);
        }

        _accrueAccountMarkets(borrower);

        if (info.borrowCap != 0) {
            uint256 newTotalBorrows = IMarket(market).totalBorrows() + borrowAmount;
            if (newTotalBorrows > info.borrowCap) revert BorrowCapExceeded(market, info.borrowCap);
        }

        (, uint256 shortfall) = _hypotheticalLiquidity(borrower, market, 0, borrowAmount);
        if (shortfall != 0) revert InsufficientLiquidity();
    }

    function repayBorrowAllowed(address market, address, address, uint256) external view {
        if (!markets[market].isListed) revert MarketNotListed(market);
    }

    function liquidateBorrowAllowed(
        address borrowedMarket,
        address collateralMarket,
        address liquidator,
        address borrower,
        uint256 repayAmount
    ) external nonReentrant {
        if (!markets[borrowedMarket].isListed) revert MarketNotListed(borrowedMarket);
        if (!markets[collateralMarket].isListed) revert MarketNotListed(collateralMarket);
        if (liquidator == borrower) revert SelfLiquidation();
        if (repayAmount == 0) revert ZeroAmount();

        _accrueAccountMarkets(borrower);
        IMarket(collateralMarket).accrueInterest();

        (, uint256 shortfall) = _hypotheticalLiquidity(borrower, address(0), 0, 0);
        if (shortfall == 0) revert NoShortfall(borrower);

        uint256 borrowBalance = IMarket(borrowedMarket).borrowBalanceStored(borrower);
        uint256 maxRepayAmount = Math.mulDiv(borrowBalance, closeFactorMantissa, MANTISSA);
        if (repayAmount > maxRepayAmount) revert RepayAmountTooLarge(repayAmount, maxRepayAmount);
    }

    function seizeAllowed(address collateralMarket, address borrowedMarket, address, address, uint256) external view {
        if (!markets[collateralMarket].isListed) revert MarketNotListed(collateralMarket);
        if (!markets[borrowedMarket].isListed) revert MarketNotListed(borrowedMarket);
        if (seizeGuardianPaused) revert SeizePaused();
    }

    function transferAllowed(address market, address from, address, uint256 transferTokens) external view {
        if (transferGuardianPaused) revert TransferPaused();
        if (!markets[market].isListed) revert MarketNotListed(market);
        if (!accountMembership[from][market]) return;
        if (!_hasAnyBorrow(from)) return; // debt-free senders cannot create a shortfall
        (, uint256 shortfall) = _hypotheticalLiquidity(from, market, transferTokens, 0);
        if (shortfall != 0) revert InsufficientLiquidity();
    }

    /// @notice Shares of `collateralMarket` seized for repaying `repayAmount` of `borrowedMarket`.
    /// @dev seizeShares = repayAmount * priceBorrowed * incentive / (priceCollateral * exchangeRate),
    ///      computed in USD terms with each leg normalized by its underlying decimals. Rounds down.
    function liquidateCalculateSeizeTokens(address borrowedMarket, address collateralMarket, uint256 repayAmount)
        external
        view
        returns (uint256)
    {
        uint256 repayValueUSD = underlyingValueUSD(borrowedMarket, repayAmount);
        uint256 seizeValueUSD = Math.mulDiv(repayValueUSD, liquidationIncentiveMantissa, MANTISSA);
        uint256 priceCollateral = oracle.getUnderlyingPrice(collateralMarket);
        uint256 collateralDecimals = markets[collateralMarket].underlyingDecimals;
        uint256 seizeUnderlying = Math.mulDiv(seizeValueUSD, 10 ** collateralDecimals, priceCollateral);
        uint256 exchangeRate = IMarket(collateralMarket).exchangeRateStored();
        return Math.mulDiv(seizeUnderlying, MANTISSA, exchangeRate);
    }

    // ------------------------------------------------------------------ internals
    function _listedMarket(address market) internal view returns (MarketInfo storage info) {
        info = markets[market];
        if (!info.isListed) revert MarketNotListed(market);
    }

    function _accrueAccountMarkets(address account) internal {
        address[] memory assets = _accountAssets[account];
        for (uint256 i = 0; i < assets.length; ++i) {
            IMarket(assets[i]).accrueInterest();
        }
    }

    /// @dev True if the account owes anything in any entered market. Borrows only ever
    ///      exist in entered markets (borrow auto-enters; exit requires zero balance),
    ///      so scanning entered markets is exhaustive.
    function _hasAnyBorrow(address account) internal view returns (bool) {
        address[] memory assets = _accountAssets[account];
        for (uint256 i = 0; i < assets.length; ++i) {
            if (IMarket(assets[i]).borrowBalanceStored(account) != 0) return true;
        }
        return false;
    }

    function _accountValues(address account, address marketModify, uint256 redeemTokens, uint256 borrowAmount)
        internal
        view
        returns (uint256 collateralUSD, uint256 borrowUSD)
    {
        address[] memory assets = _accountAssets[account];
        for (uint256 i = 0; i < assets.length; ++i) {
            address market = assets[i];
            MarketInfo memory info = markets[market];
            uint256 price = oracle.getUnderlyingPrice(market);
            uint256 decimalScale = 10 ** uint256(info.underlyingDecimals);

            uint256 shareBalance = IMarket(market).balanceOf(account);
            if (market == marketModify) {
                shareBalance = shareBalance > redeemTokens ? shareBalance - redeemTokens : 0;
            }
            if (shareBalance != 0 && info.collateralFactorMantissa != 0) {
                uint256 exchangeRate = IMarket(market).exchangeRateStored();
                uint256 underlyingAmount = Math.mulDiv(shareBalance, exchangeRate, MANTISSA);
                uint256 valueUSD = Math.mulDiv(underlyingAmount, price, decimalScale);
                collateralUSD += Math.mulDiv(valueUSD, info.collateralFactorMantissa, MANTISSA);
            }

            uint256 borrowBalance = IMarket(market).borrowBalanceStored(account);
            if (market == marketModify) {
                borrowBalance += borrowAmount;
            }
            if (borrowBalance != 0) {
                borrowUSD += Math.mulDiv(borrowBalance, price, decimalScale);
            }
        }
    }

    function _hypotheticalLiquidity(address account, address marketModify, uint256 redeemTokens, uint256 borrowAmount)
        internal
        view
        returns (uint256 liquidity, uint256 shortfall)
    {
        (uint256 collateralUSD, uint256 borrowUSD) = _accountValues(account, marketModify, redeemTokens, borrowAmount);
        if (collateralUSD >= borrowUSD) {
            liquidity = collateralUSD - borrowUSD;
        } else {
            shortfall = borrowUSD - collateralUSD;
        }
    }
}
