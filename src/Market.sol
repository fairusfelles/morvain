// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IComptroller} from "./interfaces/IComptroller.sol";
import {IInterestRateModel} from "./interfaces/IInterestRateModel.sol";

/// @title Market
/// @notice Compound-style lending market (cToken) for a single ERC20 underlying.
/// @dev Suppliers mint shares (this ERC20) in exchange for underlying; shares appreciate
///      against the underlying as borrowers pay interest. Borrowers post shares in entered
///      markets as collateral (see Comptroller) and draw underlying against them.
///
///      Accounting notes:
///      - Exchange rate = (cash + totalBorrows - totalReserves + VIRTUAL_ASSETS) * 1e18
///        / (totalSupply + VIRTUAL_SHARES). The virtual offset (ERC4626-style) makes the
///        first-depositor/donation inflation attack unprofitable: an attacker must donate
///        ~VIRTUAL_SHARES times more than the victim's deposit to steal a meaningful amount.
///      - Share decimals mirror the underlying decimals; the exchange rate is a 1e18 mantissa
///        of underlying-raw per share-raw, so mixed-decimal underlyings (6/8/18) work unchanged.
///      - Rounding favors the protocol where it matters: shares minted and assets redeemed
///        round down. Borrow balances truncate (Compound-style) so aggregate borrows always
///        cover the sum of individual balances and full repays cannot underflow.
///      - Underlying transfers measure the actual received balance delta, so fee-on-transfer
///        underlyings cannot corrupt accounting (rebasing underlyings are NOT supported).
///      - Interest accrues per second via the JumpRateModel (see that contract for why).
contract Market is ERC20, ReentrancyGuard, Ownable2Step {
    using SafeERC20 for IERC20;

    uint256 internal constant MANTISSA = 1e18;
    /// @notice Virtual offset defending against first-depositor exchange-rate inflation.
    uint256 public constant VIRTUAL_ASSETS = 1;
    uint256 public constant VIRTUAL_SHARES = 1_000_000;
    /// @notice Maximum reserve factor (50%).
    uint256 public constant RESERVE_FACTOR_MAX = 0.5e18;
    /// @notice Maximum borrow rate: 1000% APR expressed per second.
    uint256 public constant BORROW_RATE_MAX_PER_SECOND = (10 * MANTISSA) / 365 days;

    struct BorrowSnapshot {
        uint256 principal;
        uint256 interestIndex;
    }

    IERC20 public immutable underlyingToken;
    uint8 private immutable _decimals;

    IComptroller public comptroller;
    IInterestRateModel public interestRateModel;

    uint256 public totalBorrows;
    uint256 public totalReserves;
    uint256 public borrowIndex;
    uint256 public accrualTimestamp;
    uint256 public reserveFactorMantissa;

    mapping(address account => BorrowSnapshot) internal _accountBorrows;

    /// @dev True while a seize transfer is executing, so the ERC20 transfer hook does not
    ///      apply the ordinary transfer-liquidity check to liquidation seizures.
    bool private _seizing;

    // ------------------------------------------------------------------ events
    event Mint(address indexed minter, uint256 mintAmount, uint256 mintTokens);
    event Redeem(address indexed redeemer, uint256 redeemAmount, uint256 redeemTokens);
    event Borrow(address indexed borrower, uint256 borrowAmount, uint256 accountBorrows, uint256 totalBorrows);
    event RepayBorrow(
        address indexed payer, address indexed borrower, uint256 repayAmount, uint256 accountBorrows, uint256 totalBorrows
    );
    event LiquidateBorrow(
        address indexed liquidator,
        address indexed borrower,
        uint256 repayAmount,
        address indexed collateralMarket,
        uint256 seizeTokens
    );
    event Seize(address indexed liquidator, address indexed borrower, uint256 seizeTokens);
    event AccrueInterest(uint256 cashPrior, uint256 interestAccumulated, uint256 borrowIndex, uint256 totalBorrows);
    event NewComptroller(address indexed oldComptroller, address indexed newComptroller);
    event NewInterestRateModel(address indexed oldModel, address indexed newModel);
    event NewReserveFactor(uint256 oldReserveFactor, uint256 newReserveFactor);
    event ReservesReduced(address indexed admin, uint256 reduceAmount, uint256 newTotalReserves);

    // ------------------------------------------------------------------ errors
    error ZeroAddress();
    error ZeroAmount();
    error ZeroShares();
    error InsufficientCash(uint256 requested, uint256 available);
    error InsufficientShares(uint256 requested, uint256 available);
    error BorrowRateTooHigh(uint256 borrowRatePerSecond);
    error ReserveFactorTooHigh(uint256 reserveFactor);
    error ReduceReservesTooLarge(uint256 amount, uint256 totalReserves);
    error CallerNotMarket(address caller);
    error NoCollateralToSeize();
    error NothingToRepay();

    constructor(
        address underlying_,
        address comptroller_,
        address interestRateModel_,
        uint256 reserveFactorMantissa_,
        string memory name_,
        string memory symbol_,
        address admin_
    ) ERC20(name_, symbol_) Ownable(admin_) {
        if (underlying_ == address(0) || comptroller_ == address(0) || interestRateModel_ == address(0)) {
            revert ZeroAddress();
        }
        if (admin_ == address(0)) revert ZeroAddress();
        if (reserveFactorMantissa_ > RESERVE_FACTOR_MAX) revert ReserveFactorTooHigh(reserveFactorMantissa_);

        underlyingToken = IERC20(underlying_);
        _decimals = IERC20Metadata(underlying_).decimals();
        comptroller = IComptroller(comptroller_);
        interestRateModel = IInterestRateModel(interestRateModel_);
        reserveFactorMantissa = reserveFactorMantissa_;
        borrowIndex = MANTISSA;
        accrualTimestamp = block.timestamp;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function underlying() external view returns (address) {
        return address(underlyingToken);
    }

    // ------------------------------------------------------------------ interest accrual
    /// @notice Accrue interest up to the current block timestamp. Idempotent within a timestamp.
    function accrueInterest() public {
        uint256 currentTimestamp = block.timestamp;
        uint256 priorTimestamp = accrualTimestamp;
        if (currentTimestamp == priorTimestamp) return;

        uint256 cashPrior = getCashPrior();
        uint256 borrowsPrior = totalBorrows;
        uint256 reservesPrior = totalReserves;
        uint256 borrowIndexPrior = borrowIndex;

        uint256 borrowRate = interestRateModel.getBorrowRatePerSecond(cashPrior, borrowsPrior, reservesPrior);
        if (borrowRate > BORROW_RATE_MAX_PER_SECOND) revert BorrowRateTooHigh(borrowRate);

        uint256 elapsed = currentTimestamp - priorTimestamp;
        uint256 simpleInterestFactor = borrowRate * elapsed;
        uint256 interestAccumulated = Math.mulDiv(simpleInterestFactor, borrowsPrior, MANTISSA);

        totalBorrows = borrowsPrior + interestAccumulated;
        totalReserves = reservesPrior + Math.mulDiv(interestAccumulated, reserveFactorMantissa, MANTISSA);
        borrowIndex = borrowIndexPrior + Math.mulDiv(simpleInterestFactor, borrowIndexPrior, MANTISSA);
        accrualTimestamp = currentTimestamp;

        emit AccrueInterest(cashPrior, interestAccumulated, borrowIndex, totalBorrows);
    }

    /// @notice Underlying cash held by this market.
    function getCashPrior() public view returns (uint256) {
        return underlyingToken.balanceOf(address(this));
    }

    /// @notice Exchange rate (underlying-raw per share-raw, 1e18 mantissa) from stored state.
    function exchangeRateStored() public view returns (uint256) {
        uint256 totalCash = getCashPrior();
        uint256 numerator = totalCash + totalBorrows - totalReserves + VIRTUAL_ASSETS;
        uint256 denominator = totalSupply() + VIRTUAL_SHARES;
        return Math.mulDiv(numerator, MANTISSA, denominator);
    }

    /// @notice Exchange rate after accruing interest to now.
    function exchangeRateCurrent() external returns (uint256) {
        accrueInterest();
        return exchangeRateStored();
    }

    /// @notice Borrow balance of an account from stored state.
    /// @dev Rounds down (truncation), matching Compound: interest accrual also truncates,
    ///      which keeps `totalBorrows >= sum of borrow balances` so a full repay can never
    ///      underflow the aggregate. The sub-wei dust favors borrowers by <1 wei per account.
    function borrowBalanceStored(address account) public view returns (uint256) {
        BorrowSnapshot memory snapshot = _accountBorrows[account];
        if (snapshot.principal == 0) return 0;
        return Math.mulDiv(snapshot.principal, borrowIndex, snapshot.interestIndex);
    }

    /// @notice Borrow balance after accruing interest to now.
    function borrowBalanceCurrent(address account) external returns (uint256) {
        accrueInterest();
        return borrowBalanceStored(account);
    }

    /// @notice (shareBalance, borrowBalance, exchangeRate) from stored state.
    function getAccountSnapshot(address account)
        external
        view
        returns (uint256 shareBalance, uint256 borrowBalance, uint256 exchangeRate)
    {
        return (balanceOf(account), borrowBalanceStored(account), exchangeRateStored());
    }

    function getBorrowRatePerSecond() external view returns (uint256) {
        return interestRateModel.getBorrowRatePerSecond(getCashPrior(), totalBorrows, totalReserves);
    }

    function getSupplyRatePerSecond() external view returns (uint256) {
        return interestRateModel.getSupplyRatePerSecond(
            getCashPrior(), totalBorrows, totalReserves, reserveFactorMantissa
        );
    }

    // ------------------------------------------------------------------ supply / redeem
    /// @notice Supply underlying and mint market shares.
    function mint(uint256 mintAmount) external nonReentrant returns (uint256 mintTokens) {
        if (mintAmount == 0) revert ZeroAmount();
        accrueInterest();
        comptroller.mintAllowed(address(this), msg.sender, mintAmount);

        uint256 exchangeRate = exchangeRateStored();
        uint256 balanceBefore = getCashPrior();
        underlyingToken.safeTransferFrom(msg.sender, address(this), mintAmount);
        uint256 actualAmount = getCashPrior() - balanceBefore;
        if (actualAmount == 0) revert ZeroAmount();

        mintTokens = Math.mulDiv(actualAmount, MANTISSA, exchangeRate);
        if (mintTokens == 0) revert ZeroShares();
        _mint(msg.sender, mintTokens);
        emit Mint(msg.sender, actualAmount, mintTokens);
    }

    /// @notice Redeem shares for underlying.
    function redeem(uint256 redeemTokens) external nonReentrant returns (uint256 redeemAmount) {
        if (redeemTokens == 0) revert ZeroAmount();
        accrueInterest();
        redeemAmount = _redeem(msg.sender, redeemTokens);
    }

    /// @notice Redeem shares worth exactly `redeemAmount` of underlying (share burn rounds up,
    ///         so the amount paid out is always >= the requested amount).
    function redeemUnderlying(uint256 redeemAmount) external nonReentrant returns (uint256 redeemTokens) {
        if (redeemAmount == 0) revert ZeroAmount();
        accrueInterest();
        uint256 exchangeRate = exchangeRateStored();
        redeemTokens = Math.mulDiv(redeemAmount, MANTISSA, exchangeRate, Math.Rounding.Ceil);
        _redeem(msg.sender, redeemTokens);
    }

    function _redeem(address redeemer, uint256 redeemTokens) internal returns (uint256 redeemAmount) {
        comptroller.redeemAllowed(address(this), redeemer, redeemTokens);
        uint256 shareBalance = balanceOf(redeemer);
        if (redeemTokens > shareBalance) revert InsufficientShares(redeemTokens, shareBalance);

        redeemAmount = Math.mulDiv(redeemTokens, exchangeRateStored(), MANTISSA);
        if (redeemAmount == 0) revert ZeroAmount();
        uint256 cash = getCashPrior();
        if (redeemAmount > cash) revert InsufficientCash(redeemAmount, cash);

        _burn(redeemer, redeemTokens);
        underlyingToken.safeTransfer(redeemer, redeemAmount);
        emit Redeem(redeemer, redeemAmount, redeemTokens);
    }

    // ------------------------------------------------------------------ borrow / repay
    /// @notice Borrow underlying against collateral posted in entered markets.
    function borrow(uint256 borrowAmount) external nonReentrant {
        if (borrowAmount == 0) revert ZeroAmount();
        accrueInterest();
        comptroller.borrowAllowed(address(this), msg.sender, borrowAmount);

        uint256 cash = getCashPrior();
        if (borrowAmount > cash) revert InsufficientCash(borrowAmount, cash);

        uint256 newBorrowBalance = borrowBalanceStored(msg.sender) + borrowAmount;
        _accountBorrows[msg.sender] = BorrowSnapshot({principal: newBorrowBalance, interestIndex: borrowIndex});
        totalBorrows += borrowAmount;

        underlyingToken.safeTransfer(msg.sender, borrowAmount);
        emit Borrow(msg.sender, borrowAmount, newBorrowBalance, totalBorrows);
    }

    /// @notice Repay own borrow. `type(uint256).max` repays the full balance; overpayment is capped.
    function repayBorrow(uint256 repayAmount) external nonReentrant returns (uint256 actualRepayAmount) {
        accrueInterest();
        return _repayBorrow(msg.sender, msg.sender, repayAmount);
    }

    /// @notice Repay another account's borrow (e.g. to restore its health).
    function repayBorrowBehalf(address borrower, uint256 repayAmount)
        external
        nonReentrant
        returns (uint256 actualRepayAmount)
    {
        accrueInterest();
        return _repayBorrow(msg.sender, borrower, repayAmount);
    }

    function _repayBorrow(address payer, address borrower, uint256 repayAmount)
        internal
        returns (uint256 actualRepayAmount)
    {
        comptroller.repayBorrowAllowed(address(this), payer, borrower, repayAmount);
        uint256 borrowBalance = borrowBalanceStored(borrower);
        if (borrowBalance == 0) revert NothingToRepay();

        actualRepayAmount = repayAmount == type(uint256).max ? borrowBalance : Math.min(repayAmount, borrowBalance);
        if (actualRepayAmount == 0) revert ZeroAmount();

        uint256 balanceBefore = getCashPrior();
        underlyingToken.safeTransferFrom(payer, address(this), actualRepayAmount);
        uint256 received = getCashPrior() - balanceBefore;
        if (received == 0) revert ZeroAmount();
        actualRepayAmount = Math.min(received, borrowBalance);

        uint256 newBorrowBalance = borrowBalance - actualRepayAmount;
        _accountBorrows[borrower] = BorrowSnapshot({principal: newBorrowBalance, interestIndex: borrowIndex});
        // Saturating subtraction as belt-and-suspenders: repay must never brick on dust.
        totalBorrows = totalBorrows > actualRepayAmount ? totalBorrows - actualRepayAmount : 0;

        emit RepayBorrow(payer, borrower, actualRepayAmount, newBorrowBalance, totalBorrows);
    }

    // ------------------------------------------------------------------ liquidation
    /// @notice Liquidate an undercollateralized borrower: repay part of their debt in this
    ///         market and seize shares of `collateralMarket` at the liquidation incentive.
    function liquidateBorrow(address borrower, uint256 repayAmount, address collateralMarket) external nonReentrant {
        if (repayAmount == 0) revert ZeroAmount();
        accrueInterest();
        comptroller.liquidateBorrowAllowed(address(this), collateralMarket, msg.sender, borrower, repayAmount);

        uint256 actualRepayAmount = _repayBorrow(msg.sender, borrower, repayAmount);

        uint256 seizeTokens = comptroller.liquidateCalculateSeizeTokens(address(this), collateralMarket, actualRepayAmount);
        Market collateral = Market(collateralMarket);
        uint256 borrowerShares = collateral.balanceOf(borrower);
        if (seizeTokens > borrowerShares) seizeTokens = borrowerShares;
        if (seizeTokens == 0) revert NoCollateralToSeize();

        collateral.seize(msg.sender, borrower, seizeTokens);
        emit LiquidateBorrow(msg.sender, borrower, actualRepayAmount, collateralMarket, seizeTokens);
    }

    /// @notice Seize collateral shares from a borrower. Only callable by a listed borrowed market
    ///         during `liquidateBorrow`.
    function seize(address liquidator, address borrower, uint256 seizeTokens) external nonReentrant {
        if (!comptroller.isMarket(msg.sender)) revert CallerNotMarket(msg.sender);
        comptroller.seizeAllowed(address(this), msg.sender, liquidator, borrower, seizeTokens);
        uint256 borrowerShares = balanceOf(borrower);
        if (seizeTokens > borrowerShares) revert InsufficientShares(seizeTokens, borrowerShares);

        _seizing = true;
        _transfer(borrower, liquidator, seizeTokens);
        _seizing = false;
        emit Seize(liquidator, borrower, seizeTokens);
    }

    // ------------------------------------------------------------------ ERC20 transfer hook
    /// @dev Ordinary share transfers must not push the sender into shortfall (Compound rule).
    ///      Mints, burns, and liquidation seizures bypass this check (they have their own hooks).
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && !_seizing) {
            comptroller.transferAllowed(address(this), from, to, value);
        }
        super._update(from, to, value);
    }

    // ------------------------------------------------------------------ admin
    function setComptroller(address newComptroller) external onlyOwner {
        if (newComptroller == address(0)) revert ZeroAddress();
        emit NewComptroller(address(comptroller), newComptroller);
        comptroller = IComptroller(newComptroller);
    }

    function setInterestRateModel(address newModel) external onlyOwner {
        if (newModel == address(0)) revert ZeroAddress();
        accrueInterest();
        emit NewInterestRateModel(address(interestRateModel), newModel);
        interestRateModel = IInterestRateModel(newModel);
    }

    function setReserveFactor(uint256 newReserveFactorMantissa) external onlyOwner {
        if (newReserveFactorMantissa > RESERVE_FACTOR_MAX) revert ReserveFactorTooHigh(newReserveFactorMantissa);
        accrueInterest();
        emit NewReserveFactor(reserveFactorMantissa, newReserveFactorMantissa);
        reserveFactorMantissa = newReserveFactorMantissa;
    }

    /// @notice Withdraw accumulated reserves to the admin (protocol revenue).
    function reduceReserves(uint256 reduceAmount) external onlyOwner nonReentrant {
        accrueInterest();
        if (reduceAmount > totalReserves) revert ReduceReservesTooLarge(reduceAmount, totalReserves);
        uint256 cash = getCashPrior();
        if (reduceAmount > cash) revert InsufficientCash(reduceAmount, cash);
        totalReserves -= reduceAmount;
        underlyingToken.safeTransfer(owner(), reduceAmount);
        emit ReservesReduced(owner(), reduceAmount, totalReserves);
    }
}
