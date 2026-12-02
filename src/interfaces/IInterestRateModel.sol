// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Interest rate model interface. Rates are per-second, 1e18-scaled mantissas.
interface IInterestRateModel {
    function utilizationRate(uint256 cash, uint256 borrows, uint256 reserves) external view returns (uint256);
    function getBorrowRatePerSecond(uint256 cash, uint256 borrows, uint256 reserves) external view returns (uint256);
    function getSupplyRatePerSecond(uint256 cash, uint256 borrows, uint256 reserves, uint256 reserveFactorMantissa)
        external
        view
        returns (uint256);
}
