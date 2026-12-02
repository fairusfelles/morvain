// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Price oracle interface. Prices are USD per whole underlying token, scaled by 1e18.
interface IPriceOracle {
    /// @notice Returns the USD price (1e18-scaled) of one whole unit of the market's underlying.
    /// @dev MUST revert if no valid price exists (unset, zero, or stale) so callers fail closed.
    function getUnderlyingPrice(address market) external view returns (uint256);
}
