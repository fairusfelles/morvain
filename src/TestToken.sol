// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title TestToken
/// @notice TESTNET-ONLY mintable ERC20 used as lending-market underlying (tUSD, tETH, tBTC).
/// @dev Anyone can claim a fixed faucet amount once per cooldown period. These tokens have
///      no value and MUST NOT be deployed or used on mainnet.
contract TestToken is ERC20, Ownable2Step {
    uint8 private immutable _decimals;

    /// @notice Amount minted per faucet claim (raw units).
    uint256 public immutable faucetAmount;
    /// @notice Seconds between faucet claims per address.
    uint256 public immutable faucetCooldown;

    mapping(address account => uint256 lastClaimAt) public lastClaimAt;

    event FaucetClaim(address indexed account, uint256 amount);

    error FaucetCooldownActive(uint256 nextClaimAt);
    error ZeroAddress();

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        uint256 faucetAmount_,
        uint256 faucetCooldown_,
        address admin_
    ) ERC20(name_, symbol_) Ownable(admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        _decimals = decimals_;
        faucetAmount = faucetAmount_;
        faucetCooldown = faucetCooldown_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @notice Claim test tokens from the faucet (rate-limited per address).
    function faucet() external {
        uint256 nextClaimAt = lastClaimAt[msg.sender] + faucetCooldown;
        if (block.timestamp < nextClaimAt) revert FaucetCooldownActive(nextClaimAt);
        lastClaimAt[msg.sender] = block.timestamp;
        _mint(msg.sender, faucetAmount);
        emit FaucetClaim(msg.sender, faucetAmount);
    }

    /// @notice Owner mint for seeding liquidity in tests/deployments. Testnet only.
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }
}
