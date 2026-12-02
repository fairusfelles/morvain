// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title WzkLTC
/// @notice Canonical 1:1 wrapper for native zkLTC (WETH9 pattern).
/// @dev The lending markets only speak ERC20. Wrapping the native gas asset lets the
///      zkLTC market reuse the exact same audited market code path as every ERC20 market
///      instead of duplicating mint/borrow/liquidate logic in a payable native variant.
///      zkLTC sent to this contract outside of `deposit` (e.g. force-sent via selfdestruct)
///      is not redeemable; only deposited balances mint WzkLTC.
contract WzkLTC is ERC20, ReentrancyGuard {
    event Deposit(address indexed account, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);

    error ZeroAmount();
    error TransferFailed();

    constructor() ERC20("Wrapped zkLTC", "WzkLTC") {}

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    /// @notice Wrap native zkLTC into WzkLTC.
    function deposit() public payable {
        if (msg.value == 0) revert ZeroAmount();
        _mint(msg.sender, msg.value);
        emit Deposit(msg.sender, msg.value);
    }

    /// @notice Unwrap WzkLTC back into native zkLTC.
    function withdraw(uint256 amount) public nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _burn(msg.sender, amount);
        emit Withdrawal(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    receive() external payable {
        deposit();
    }
}
