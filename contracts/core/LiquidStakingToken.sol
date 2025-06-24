// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20BurnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "../interfaces/ILiquidStaking.sol";

/**
 * @title LiquidStakingToken (stBTC)
 * @notice Rebasing liquid staking token representing staked BTC
 * @dev Implements share-based accounting with dynamic token balance
 */
contract LiquidStakingToken is 
    Initializable,
    ERC20Upgradeable,
    ERC20BurnableUpgradeable,
    PausableUpgradeable,
    AccessControlUpgradeable,
    UUPSUpgradeable,
    ILiquidStaking 
{
    // Role definitions
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant REBASER_ROLE = keccak256("REBASER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    // Constants
    uint256 private constant SHARE_PRICE_PRECISION = 1e18;
    uint256 private constant INITIAL_SHARE_PRICE = 1e18;

    // State variables
    address public stakingVault;
    uint256 public totalShares;
    uint256 public sharePrice;
    uint256 public maxTotalSupply;
    bool public transfersPaused;
    
    // Share balances
    mapping(address => uint256) private shares;
    mapping(address => mapping(address => uint256)) private allowedShares;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initialize the liquid staking token
     * @param _name Token name
     * @param _symbol Token symbol
     * @param _stakingVault Address of the staking vault
     */
    function initialize(
        string memory _name,
        string memory _symbol,
        address _stakingVault
    ) public initializer {
        if (_stakingVault == address(0)) revert ZeroAddress();

        __ERC20_init(_name, _symbol);
        __ERC20Burnable_init();
        __Pausable_init();
        __AccessControl_init();
        __UUPSUpgradeable_init();

        stakingVault = _stakingVault;
        sharePrice = INITIAL_SHARE_PRICE;
        maxTotalSupply = 21_000_000 * 1e8; // 21M BTC in satoshis

        // Setup roles
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(MINTER_ROLE, _stakingVault);
        _grantRole(BURNER_ROLE, _stakingVault);
        _grantRole(REBASER_ROLE, _stakingVault);
        _grantRole(PAUSER_ROLE, msg.sender);
        _grantRole(UPGRADER_ROLE, msg.sender);
    }

    /**
     * @notice Get total supply based on shares and price
     * @return Total supply of tokens
     */
    function totalSupply() public view override(ERC20Upgradeable, IERC20) returns (uint256) {
        return (totalShares * sharePrice) / SHARE_PRICE_PRECISION;
    }

    /**
     * @notice Get balance of an account based on shares
     * @param account Address to check
     * @return Balance of the account
     */
    function balanceOf(address account) public view override(ERC20Upgradeable, IERC20) returns (uint256) {
        return getAmountByShares(shares[account]);
    }

    /**
     * @notice Transfer tokens
     * @param to Recipient address
     * @param amount Amount to transfer
     * @return Success status
     */
    function transfer(address to, uint256 amount) public override(ERC20Upgradeable, IERC20) returns (bool) {
        if (transfersPaused) revert TransfersPaused();
        
        uint256 sharesToTransfer = getSharesByAmount(amount);
        _transferShares(msg.sender, to, sharesToTransfer);
        
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    /**
     * @notice Transfer tokens from one address to another
     * @param from Sender address
     * @param to Recipient address
     * @param amount Amount to transfer
     * @return Success status
     */
    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) public override(ERC20Upgradeable, IERC20) returns (bool) {
        if (transfersPaused) revert TransfersPaused();
        
        uint256 sharesToTransfer = getSharesByAmount(amount);
        
        uint256 currentAllowance = allowance(from, msg.sender);
        if (currentAllowance != type(uint256).max) {
            if (currentAllowance < amount) revert ERC20InsufficientAllowance(msg.sender, currentAllowance, amount);
            
            uint256 shareAllowance = allowedShares[from][msg.sender];
            allowedShares[from][msg.sender] = shareAllowance - sharesToTransfer;
        }
        
        _transferShares(from, to, sharesToTransfer);
        
        emit Transfer(from, to, amount);
        return true;
    }

    /**
     * @notice Approve spending of tokens
     * @param spender Spender address
     * @param amount Amount to approve
     * @return Success status
     */
    function approve(address spender, uint256 amount) public override(ERC20Upgradeable, IERC20) returns (bool) {
        uint256 sharesToApprove = getSharesByAmount(amount);
        allowedShares[msg.sender][spender] = sharesToApprove;
        
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    /**
     * @notice Get spending allowance
     * @param owner Owner address
     * @param spender Spender address
     * @return Allowance amount
     */
    function allowance(address owner, address spender) public view override(ERC20Upgradeable, IERC20) returns (uint256) {
        return getAmountByShares(allowedShares[owner][spender]);
    }

    /**
     * @notice Get shares of an account
     * @param account Address to check
     * @return Number of shares
     */
    function sharesOf(address account) public view override returns (uint256) {
        return shares[account];
    }

    /**
     * @notice Mint new tokens
     * @param recipient Address to mint to
     * @param sharesToMint Number of shares to mint
     * @return amount Amount of tokens minted
     */
    function mint(address recipient, uint256 sharesToMint) external override onlyRole(MINTER_ROLE) returns (uint256 amount) {
        if (sharesToMint == 0) revert ZeroShares();
        
        amount = getAmountByShares(sharesToMint);
        if (totalSupply() + amount > maxTotalSupply) revert ExceedsMaxSupply();
        
        totalShares += sharesToMint;
        shares[recipient] += sharesToMint;
        
        emit Transfer(address(0), recipient, amount);
        emit SharesMinted(recipient, sharesToMint, amount);
        
        return amount;
    }

    /**
     * @notice Burn tokens
     * @param account Address to burn from
     * @param sharesToBurn Number of shares to burn
     * @return amount Amount of tokens burned
     */
    function burn(address account, uint256 sharesToBurn) external override onlyRole(BURNER_ROLE) returns (uint256 amount) {
        if (sharesToBurn == 0) revert ZeroShares();
        if (shares[account] < sharesToBurn) revert InsufficientShares();
        
        amount = getAmountByShares(sharesToBurn);
        
        totalShares -= sharesToBurn;
        shares[account] -= sharesToBurn;
        
        emit Transfer(account, address(0), amount);
        emit SharesBurned(account, sharesToBurn, amount);
        
        return amount;
    }

    /**
     * @notice Burn tokens (ERC20Burnable interface)
     * @param amount Amount to burn
     */
    function burn(uint256 amount) public override(ERC20BurnableUpgradeable) {
        uint256 sharesToBurn = getSharesByAmount(amount);
        if (shares[msg.sender] < sharesToBurn) revert InsufficientShares();
        
        totalShares -= sharesToBurn;
        shares[msg.sender] -= sharesToBurn;
        
        emit Transfer(msg.sender, address(0), amount);
        emit SharesBurned(msg.sender, sharesToBurn, amount);
    }

    /**
     * @notice Execute rebase to update token price
     * @param newTotalValue New total value backing all tokens
     */
    function rebase(uint256 newTotalValue) external override onlyRole(REBASER_ROLE) {
        if (totalShares == 0) return;
        
        uint256 oldTotalSupply = totalSupply();
        uint256 oldSharePrice = sharePrice;
        
        // Calculate new share price
        sharePrice = (newTotalValue * SHARE_PRICE_PRECISION) / totalShares;
        
        uint256 newTotalSupply = totalSupply();
        
        // Emit rebase event
        emit RebaseExecuted(oldTotalSupply, newTotalSupply, sharePrice);
        
        // Emit transfer events for all holders to update balances in explorers
        if (newTotalSupply > oldTotalSupply) {
            emit Transfer(address(0), address(this), newTotalSupply - oldTotalSupply);
        } else if (newTotalSupply < oldTotalSupply) {
            emit Transfer(address(this), address(0), oldTotalSupply - newTotalSupply);
        }
    }

    /**
     * @notice Convert token amount to shares
     * @param amount Token amount
     * @return Number of shares
     */
    function getSharesByAmount(uint256 amount) public view override returns (uint256) {
        if (sharePrice == 0) return amount;
        return (amount * SHARE_PRICE_PRECISION) / sharePrice;
    }

    /**
     * @notice Convert shares to token amount
     * @param _shares Number of shares
     * @return Token amount
     */
    function getAmountByShares(uint256 _shares) public view override returns (uint256) {
        return (_shares * sharePrice) / SHARE_PRICE_PRECISION;
    }

    /**
     * @notice Transfer shares between accounts
     * @param from Sender address
     * @param to Recipient address
     * @param sharesToTransfer Number of shares to transfer
     */
    function _transferShares(address from, address to, uint256 sharesToTransfer) internal {
        if (shares[from] < sharesToTransfer) revert InsufficientShares();
        
        shares[from] -= sharesToTransfer;
        shares[to] += sharesToTransfer;
    }

    /**
     * @notice Transfer shares directly
     * @param recipient Recipient address
     * @param sharesToTransfer Number of shares to transfer
     * @return amount Amount of tokens transferred
     */
    function transferShares(address recipient, uint256 sharesToTransfer) external override returns (uint256 amount) {
        if (transfersPaused) revert TransfersPaused();
        
        _transferShares(msg.sender, recipient, sharesToTransfer);
        amount = getAmountByShares(sharesToTransfer);
        
        emit Transfer(msg.sender, recipient, amount);
        return amount;
    }

    /**
     * @notice Transfer shares from one address to another
     * @param sender Sender address
     * @param recipient Recipient address
     * @param sharesToTransfer Number of shares to transfer
     * @return amount Amount of tokens transferred
     */
    function transferSharesFrom(
        address sender,
        address recipient,
        uint256 sharesToTransfer
    ) external override returns (uint256 amount) {
        if (transfersPaused) revert TransfersPaused();
        
        uint256 currentAllowance = allowedShares[sender][msg.sender];
        if (currentAllowance < sharesToTransfer) {
            revert ERC20InsufficientAllowance(msg.sender, currentAllowance, sharesToTransfer);
        }
        
        allowedShares[sender][msg.sender] -= sharesToTransfer;
        _transferShares(sender, recipient, sharesToTransfer);
        
        amount = getAmountByShares(sharesToTransfer);
        emit Transfer(sender, recipient, amount);
        
        return amount;
    }

    /**
     * @notice Update staking vault address
     * @param newVault New staking vault address
     */
    function setStakingVault(address newVault) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newVault == address(0)) revert ZeroAddress();
        
        // Revoke roles from old vault
        revokeRole(MINTER_ROLE, stakingVault);
        revokeRole(BURNER_ROLE, stakingVault);
        revokeRole(REBASER_ROLE, stakingVault);
        
        // Grant roles to new vault
        grantRole(MINTER_ROLE, newVault);
        grantRole(BURNER_ROLE, newVault);
        grantRole(REBASER_ROLE, newVault);
        
        stakingVault = newVault;
        emit StakingVaultUpdated(newVault);
    }

    /**
     * @notice Update maximum total supply
     * @param newMaxSupply New maximum supply
     */
    function setMaxTotalSupply(uint256 newMaxSupply) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        maxTotalSupply = newMaxSupply;
        emit MaxSupplyUpdated(newMaxSupply);
    }

    /**
     * @notice Pause transfers
     */
    function pauseTransfers() external override onlyRole(PAUSER_ROLE) {
        transfersPaused = true;
        emit TransfersPaused();
    }

    /**
     * @notice Unpause transfers
     */
    function unpauseTransfers() external override onlyRole(DEFAULT_ADMIN_ROLE) {
        transfersPaused = false;
        emit TransfersUnpaused();
    }

    /**
     * @notice Pause all operations
     */
    function pause() public onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /**
     * @notice Unpause all operations
     */
    function unpause() public onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Authorize contract upgrade
     * @param newImplementation New implementation address
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    /**
     * @notice Get token decimals (8 for BTC compatibility)
     * @return Number of decimals
     */
    function decimals() public pure override returns (uint8) {
        return 8;
    }

    // Additional errors
    error ERC20InsufficientAllowance(address spender, uint256 allowance, uint256 needed);
    error ZeroAddress();
}