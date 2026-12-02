// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Market interface used by the Comptroller (risk engine).
interface IMarket {
    function underlying() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    function exchangeRateStored() external view returns (uint256);
    function borrowBalanceStored(address account) external view returns (uint256);
    function totalBorrows() external view returns (uint256);
    function accrueInterest() external;
    function seize(address liquidator, address borrower, uint256 seizeTokens) external;
}
