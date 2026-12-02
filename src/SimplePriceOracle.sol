// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IMarket} from "./interfaces/IMarket.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title SimplePriceOracle
/// @notice TESTNET-ONLY price oracle with admin-settable prices.
/// @dev WARNING: prices are set manually by the owner. This oracle MUST NOT be used on
///      mainnet or with real value: a compromised or careless owner key can move prices
///      arbitrarily and drain the protocol via liquidations/borrows. It exists so the
///      LitVM testnet deployment has deterministic, controllable prices.
///      Prices are USD per whole underlying token, scaled by 1e18 (e.g. $100 => 100e18).
///      Reads fail closed: unset/zero prices and prices older than `maxStaleness` revert.
contract SimplePriceOracle is IPriceOracle, Ownable2Step {
    struct PriceData {
        uint256 price; // USD per whole token, 1e18-scaled
        uint256 updatedAt; // block.timestamp of last update
    }

    /// @notice Sanity cap for a single price (1e27 = $1e9 per token).
    uint256 public constant MAX_PRICE = 1e27;
    uint256 public constant MIN_STALENESS = 1 hours;
    uint256 public constant MAX_STALENESS_BOUND = 90 days;

    /// @notice Maximum accepted price age in seconds.
    uint256 public maxStaleness;

    mapping(address underlying => PriceData) public prices;

    event PricePosted(address indexed underlying, uint256 price, uint256 updatedAt);
    event MaxStalenessUpdated(uint256 oldMaxStaleness, uint256 newMaxStaleness);

    error ZeroPrice();
    error PriceTooHigh(uint256 price);
    error PriceNotSet(address underlying);
    error PriceStale(address underlying, uint256 updatedAt, uint256 maxStaleness);
    error InvalidStaleness(uint256 maxStaleness);
    error ZeroAddress();

    constructor(address admin_, uint256 maxStaleness_) Ownable(admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        _setMaxStaleness(maxStaleness_);
    }

    /// @notice Set the USD price (1e18-scaled) for an underlying token. Owner only.
    function setPrice(address underlying, uint256 price) external onlyOwner {
        if (underlying == address(0)) revert ZeroAddress();
        if (price == 0) revert ZeroPrice();
        if (price > MAX_PRICE) revert PriceTooHigh(price);
        prices[underlying] = PriceData({price: price, updatedAt: block.timestamp});
        emit PricePosted(underlying, price, block.timestamp);
    }

    /// @notice Batch-set prices for several underlyings. Owner only.
    function setPrices(address[] calldata underlyings, uint256[] calldata newPrices) external onlyOwner {
        uint256 len = underlyings.length;
        require(len == newPrices.length, "length mismatch");
        for (uint256 i = 0; i < len; ++i) {
            address underlying = underlyings[i];
            uint256 price = newPrices[i];
            if (underlying == address(0)) revert ZeroAddress();
            if (price == 0) revert ZeroPrice();
            if (price > MAX_PRICE) revert PriceTooHigh(price);
            prices[underlying] = PriceData({price: price, updatedAt: block.timestamp});
            emit PricePosted(underlying, price, block.timestamp);
        }
    }

    function setMaxStaleness(uint256 newMaxStaleness) external onlyOwner {
        _setMaxStaleness(newMaxStaleness);
    }

    function _setMaxStaleness(uint256 newMaxStaleness) internal {
        if (newMaxStaleness < MIN_STALENESS || newMaxStaleness > MAX_STALENESS_BOUND) {
            revert InvalidStaleness(newMaxStaleness);
        }
        emit MaxStalenessUpdated(maxStaleness, newMaxStaleness);
        maxStaleness = newMaxStaleness;
    }

    /// @inheritdoc IPriceOracle
    function getUnderlyingPrice(address market) external view returns (uint256) {
        address underlying = IMarket(market).underlying();
        PriceData memory data = prices[underlying];
        if (data.price == 0) revert PriceNotSet(underlying);
        if (block.timestamp - data.updatedAt > maxStaleness) {
            revert PriceStale(underlying, data.updatedAt, maxStaleness);
        }
        return data.price;
    }

    /// @notice Raw price read without staleness enforcement (for UIs/diagnostics).
    function getPriceData(address underlying) external view returns (uint256 price, uint256 updatedAt) {
        PriceData memory data = prices[underlying];
        return (data.price, data.updatedAt);
    }
}
