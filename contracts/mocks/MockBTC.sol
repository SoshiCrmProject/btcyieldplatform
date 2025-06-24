// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title MockBTC
 * @notice Mock BTC token for testing purposes
 * @dev Uses 8 decimals like real BTC
 */
contract MockBTC is ERC20, Ownable {
    uint8 private constant DECIMALS = 8;

    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    /**
     * @notice Mint tokens to an address
     * @param to Address to mint to
     * @param amount Amount to mint
     */
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    /**
     * @notice Burn tokens from an address
     * @param from Address to burn from
     * @param amount Amount to burn
     */
    function burn(address from, uint256 amount) external onlyOwner {
        _burn(from, amount);
    }

    /**
     * @notice Get token decimals
     * @return Number of decimals (8 for BTC)
     */
    function decimals() public pure override returns (uint8) {
        return DECIMALS;
    }

    /**
     * @notice Faucet function for testing
     * @dev Mints 10 BTC to the caller
     */
    function faucet() external {
        _mint(msg.sender, 10 * 10**DECIMALS);
    }
}