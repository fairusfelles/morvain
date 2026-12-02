// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Comptroller (risk engine) hooks called by markets. All hooks revert when the action is not allowed.
interface IComptroller {
    function isMarket(address market) external view returns (bool);
    function mintAllowed(address market, address minter, uint256 mintAmount) external;
    function redeemAllowed(address market, address redeemer, uint256 redeemTokens) external;
    function borrowAllowed(address market, address borrower, uint256 borrowAmount) external;
    function repayBorrowAllowed(address market, address payer, address borrower, uint256 repayAmount) external;
    function liquidateBorrowAllowed(
        address borrowedMarket,
        address collateralMarket,
        address liquidator,
        address borrower,
        uint256 repayAmount
    ) external;
    function seizeAllowed(
        address collateralMarket,
        address borrowedMarket,
        address liquidator,
        address borrower,
        uint256 seizeTokens
    ) external;
    function transferAllowed(address market, address from, address to, uint256 transferTokens) external view;
    function liquidateCalculateSeizeTokens(address borrowedMarket, address collateralMarket, uint256 repayAmount)
        external
        view
        returns (uint256);
}
