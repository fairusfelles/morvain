// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IInterestRateModel} from "./interfaces/IInterestRateModel.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title JumpRateModel
/// @notice Compound-style jump interest rate model, expressed per second.
/// @dev LitVM is an Arbitrum Orbit L2 where L2 block numbers advance much faster than
///      Ethereum mainnet blocks, so a per-block model with a fixed blocks-per-year constant
///      would misprice interest. This model therefore quotes rates per second and markets
///      accrue interest over elapsed wall-clock seconds.
///      Parameters are immutable: deploy a new model to change the curve.
contract JumpRateModel is IInterestRateModel {
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    uint256 internal constant MANTISSA = 1e18;

    /// @notice Base borrow APR (1e18-scaled, per year).
    uint256 public immutable baseRatePerYear;
    /// @notice Slope of the borrow APR below the kink (1e18-scaled, per year).
    uint256 public immutable multiplierPerYear;
    /// @notice Slope of the borrow APR above the kink (1e18-scaled, per year).
    uint256 public immutable jumpMultiplierPerYear;
    /// @notice Utilization point where the slope jumps (1e18-scaled, <= 1e18).
    uint256 public immutable kinkMantissa;

    error InvalidKink(uint256 kink);

    constructor(
        uint256 baseRatePerYear_,
        uint256 multiplierPerYear_,
        uint256 jumpMultiplierPerYear_,
        uint256 kinkMantissa_
    ) {
        if (kinkMantissa_ > MANTISSA) revert InvalidKink(kinkMantissa_);
        baseRatePerYear = baseRatePerYear_;
        multiplierPerYear = multiplierPerYear_;
        jumpMultiplierPerYear = jumpMultiplierPerYear_;
        kinkMantissa = kinkMantissa_;
    }

    /// @inheritdoc IInterestRateModel
    function utilizationRate(uint256 cash, uint256 borrows, uint256 reserves) public pure returns (uint256) {
        if (borrows == 0) return 0;
        uint256 denominator = cash + borrows - reserves;
        if (denominator == 0) return MANTISSA;
        uint256 util = Math.mulDiv(borrows, MANTISSA, denominator);
        // Utilization above 100% is only possible when reserves exceed cash; cap for rate sanity.
        return util > MANTISSA ? MANTISSA : util;
    }

    /// @notice Borrow APR (1e18-scaled, per year) at the given utilization.
    function getBorrowRatePerYear(uint256 cash, uint256 borrows, uint256 reserves) public view returns (uint256) {
        uint256 util = utilizationRate(cash, borrows, reserves);
        if (util <= kinkMantissa) {
            return baseRatePerYear + Math.mulDiv(multiplierPerYear, util, MANTISSA);
        }
        uint256 normalRate = baseRatePerYear + Math.mulDiv(multiplierPerYear, kinkMantissa, MANTISSA);
        uint256 excessUtil = util - kinkMantissa;
        return normalRate + Math.mulDiv(jumpMultiplierPerYear, excessUtil, MANTISSA);
    }

    /// @inheritdoc IInterestRateModel
    function getBorrowRatePerSecond(uint256 cash, uint256 borrows, uint256 reserves) external view returns (uint256) {
        return getBorrowRatePerYear(cash, borrows, reserves) / SECONDS_PER_YEAR;
    }

    /// @inheritdoc IInterestRateModel
    function getSupplyRatePerSecond(uint256 cash, uint256 borrows, uint256 reserves, uint256 reserveFactorMantissa)
        external
        view
        returns (uint256)
    {
        uint256 util = utilizationRate(cash, borrows, reserves);
        uint256 borrowRatePerYear = getBorrowRatePerYear(cash, borrows, reserves);
        uint256 supplyRatePerYear = Math.mulDiv(
            Math.mulDiv(borrowRatePerYear, util, MANTISSA), MANTISSA - reserveFactorMantissa, MANTISSA
        );
        return supplyRatePerYear / SECONDS_PER_YEAR;
    }
}
