// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Address.sol";

/**
 * @title Treasury
 * @notice Manages protocol treasury funds with multi-sig controls
 * @dev Handles protocol revenue, expenses, and strategic reserves
 */
contract Treasury is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Address for address payable;

    // Role definitions
    bytes32 public constant TREASURER_ROLE = keccak256("TREASURER_ROLE");
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant STRATEGIST_ROLE = keccak256("STRATEGIST_ROLE");

    // Constants
    uint256 private constant BASIS_POINTS = 10000;
    uint256 private constant MAX_APPROVAL_PERIOD = 7 days;
    uint256 private constant EMERGENCY_TIMELOCK = 24 hours;

    // Budget categories
    enum Category {
        Development,
        Marketing,
        Operations,
        Legal,
        Insurance,
        Partnerships,
        Community,
        Reserve,
        Emergency
    }

    // Transaction types
    enum TransactionType {
        Transfer,
        Approve,
        Swap,
        Stake,
        Investment
    }

    // Budget allocation
    struct Budget {
        uint256 allocated;
        uint256 spent;
        uint256 limit;
        bool isActive;
    }

    // Transaction proposal
    struct Transaction {
        uint256 id;
        address proposer;
        address token;
        address recipient;
        uint256 amount;
        Category category;
        TransactionType txType;
        string description;
        bytes data;
        uint256 timestamp;
        uint256 executionTime;
        bool executed;
        bool cancelled;
        uint256 approvals;
        mapping(address => bool) hasApproved;
    }

    // Treasury metrics
    struct Metrics {
        uint256 totalIncome;
        uint256 totalExpenses;
        uint256 totalTransactions;
        mapping(Category => uint256) categoryExpenses;
        mapping(address => uint256) tokenBalances;
    }

    // State variables
    uint256 public transactionNonce;
    uint256 public requiredApprovals;
    uint256 public dailyLimit;
    uint256 public dailySpent;
    uint256 public lastResetTime;
    address public guardian;
    bool public emergencyMode;
    uint256 public emergencyActivatedTime;

    // Mappings
    mapping(uint256 => Transaction) public transactions;
    mapping(Category => Budget) public budgets;
    mapping(address => bool) public approvedTokens;
    mapping(address => uint256) public tokenLimits;
    Metrics public metrics;

    // Whitelisted addresses for operations
    mapping(address => bool) public whitelistedRecipients;

    // Events
    event TransactionProposed(
        uint256 indexed txId,
        address indexed proposer,
        address recipient,
        uint256 amount,
        Category category
    );
    event TransactionApproved(uint256 indexed txId, address indexed approver);
    event TransactionExecuted(uint256 indexed txId, address indexed executor);
    event TransactionCancelled(uint256 indexed txId);
    event BudgetUpdated(Category indexed category, uint256 allocated, uint256 limit);
    event TokenApproved(address indexed token, bool approved);
    event RecipientWhitelisted(address indexed recipient, bool whitelisted);
    event EmergencyActivated(address indexed activator);
    event EmergencyDeactivated();
    event DailyLimitUpdated(uint256 newLimit);
    event RequiredApprovalsUpdated(uint256 newRequired);

    // Errors
    error InvalidAmount();
    error InvalidRecipient();
    error TokenNotApproved();
    error BudgetExceeded();
    error DailyLimitExceeded();
    error TransactionNotFound();
    error AlreadyApproved();
    error InsufficientApprovals();
    error TransactionExpired();
    error AlreadyExecuted();
    error EmergencyOnly();
    error TimelockNotMet();
    error RecipientNotWhitelisted();

    /**
     * @notice Initialize the treasury
     * @param _guardian Emergency guardian address
     * @param _requiredApprovals Number of approvals required
     * @param _dailyLimit Daily spending limit
     */
    constructor(
        address _guardian,
        uint256 _requiredApprovals,
        uint256 _dailyLimit
    ) {
        if (_guardian == address(0)) revert InvalidRecipient();
        if (_requiredApprovals == 0) revert InvalidAmount();

        guardian = _guardian;
        requiredApprovals = _requiredApprovals;
        dailyLimit = _dailyLimit;
        lastResetTime = block.timestamp;

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(TREASURER_ROLE, msg.sender);
        _grantRole(OPERATOR_ROLE, msg.sender);

        // Initialize default budgets
        _initializeBudgets();
    }

    /**
     * @notice Propose a new transaction
     * @param token Token address (address(0) for ETH)
     * @param recipient Recipient address
     * @param amount Amount to transfer
     * @param category Budget category
     * @param txType Transaction type
     * @param description Transaction description
     * @param data Additional data for complex transactions
     * @return txId Transaction ID
     */
    function proposeTransaction(
        address token,
        address recipient,
        uint256 amount,
        Category category,
        TransactionType txType,
        string calldata description,
        bytes calldata data
    ) external onlyRole(OPERATOR_ROLE) returns (uint256 txId) {
        if (recipient == address(0)) revert InvalidRecipient();
        if (amount == 0) revert InvalidAmount();
        if (token != address(0) && !approvedTokens[token]) revert TokenNotApproved();
        if (!whitelistedRecipients[recipient] && txType == TransactionType.Transfer) {
            revert RecipientNotWhitelisted();
        }

        // Check budget
        Budget storage budget = budgets[category];
        if (budget.isActive && budget.spent + amount > budget.limit) {
            revert BudgetExceeded();
        }

        txId = ++transactionNonce;
        Transaction storage tx = transactions[txId];
        
        tx.id = txId;
        tx.proposer = msg.sender;
        tx.token = token;
        tx.recipient = recipient;
        tx.amount = amount;
        tx.category = category;
        tx.txType = txType;
        tx.description = description;
        tx.data = data;
        tx.timestamp = block.timestamp;
        tx.executionTime = block.timestamp + 1 hours; // 1 hour delay

        emit TransactionProposed(txId, msg.sender, recipient, amount, category);
    }

    /**
     * @notice Approve a transaction
     * @param txId Transaction ID
     */
    function approveTransaction(uint256 txId) external onlyRole(TREASURER_ROLE) {
        Transaction storage tx = transactions[txId];
        if (tx.id == 0) revert TransactionNotFound();
        if (tx.executed) revert AlreadyExecuted();
        if (tx.cancelled) revert TransactionNotFound();
        if (tx.hasApproved[msg.sender]) revert AlreadyApproved();
        if (block.timestamp > tx.timestamp + MAX_APPROVAL_PERIOD) revert TransactionExpired();

        tx.hasApproved[msg.sender] = true;
        tx.approvals++;

        emit TransactionApproved(txId, msg.sender);

        // Auto-execute if enough approvals
        if (tx.approvals >= requiredApprovals) {
            _executeTransaction(txId);
        }
    }

    /**
     * @notice Execute an approved transaction
     * @param txId Transaction ID
     */
    function executeTransaction(uint256 txId) external nonReentrant {
        _executeTransaction(txId);
    }

    /**
     * @notice Internal execution of transaction
     * @param txId Transaction ID
     */
    function _executeTransaction(uint256 txId) private {
        Transaction storage tx = transactions[txId];
        if (tx.id == 0) revert TransactionNotFound();
        if (tx.executed) revert AlreadyExecuted();
        if (tx.cancelled) revert TransactionNotFound();
        if (tx.approvals < requiredApprovals) revert InsufficientApprovals();
        if (block.timestamp < tx.executionTime) revert TimelockNotMet();

        // Check daily limit
        _checkDailyLimit(tx.amount);

        tx.executed = true;
        metrics.totalTransactions++;
        metrics.totalExpenses += tx.amount;
        metrics.categoryExpenses[tx.category] += tx.amount;

        // Update budget
        Budget storage budget = budgets[tx.category];
        budget.spent += tx.amount;

        // Execute transfer
        if (tx.token == address(0)) {
            // ETH transfer
            payable(tx.recipient).sendValue(tx.amount);
        } else {
            // Token transfer
            IERC20(tx.token).safeTransfer(tx.recipient, tx.amount);
            metrics.tokenBalances[tx.token] -= tx.amount;
        }

        emit TransactionExecuted(txId, msg.sender);
    }

    /**
     * @notice Cancel a transaction
     * @param txId Transaction ID
     */
    function cancelTransaction(uint256 txId) external {
        Transaction storage tx = transactions[txId];
        if (tx.id == 0) revert TransactionNotFound();
        if (tx.executed) revert AlreadyExecuted();
        
        // Only proposer or admin can cancel
        if (msg.sender != tx.proposer && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) {
            revert InvalidRecipient();
        }

        tx.cancelled = true;
        emit TransactionCancelled(txId);
    }

    /**
     * @notice Update budget for a category
     * @param category Budget category
     * @param allocated Allocated amount
     * @param limit Spending limit
     */
    function updateBudget(
        Category category,
        uint256 allocated,
        uint256 limit
    ) external onlyRole(TREASURER_ROLE) {
        Budget storage budget = budgets[category];
        budget.allocated = allocated;
        budget.limit = limit;
        budget.isActive = true;

        emit BudgetUpdated(category, allocated, limit);
    }

    /**
     * @notice Approve or revoke token
     * @param token Token address
     * @param approved Whether token is approved
     */
    function setTokenApproval(address token, bool approved) external onlyRole(DEFAULT_ADMIN_ROLE) {
        approvedTokens[token] = approved;
        emit TokenApproved(token, approved);
    }

    /**
     * @notice Whitelist or remove recipient
     * @param recipient Recipient address
     * @param whitelisted Whether recipient is whitelisted
     */
    function setRecipientWhitelist(
        address recipient,
        bool whitelisted
    ) external onlyRole(TREASURER_ROLE) {
        whitelistedRecipients[recipient] = whitelisted;
        emit RecipientWhitelisted(recipient, whitelisted);
    }

    /**
     * @notice Update daily spending limit
     * @param newLimit New daily limit
     */
    function updateDailyLimit(uint256 newLimit) external onlyRole(DEFAULT_ADMIN_ROLE) {
        dailyLimit = newLimit;
        emit DailyLimitUpdated(newLimit);
    }

    /**
     * @notice Update required approvals
     * @param newRequired New required approvals
     */
    function updateRequiredApprovals(uint256 newRequired) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newRequired == 0) revert InvalidAmount();
        requiredApprovals = newRequired;
        emit RequiredApprovalsUpdated(newRequired);
    }

    /**
     * @notice Activate emergency mode
     */
    function activateEmergency() external {
        if (msg.sender != guardian) revert InvalidRecipient();
        emergencyMode = true;
        emergencyActivatedTime = block.timestamp;
        emit EmergencyActivated(msg.sender);
    }

    /**
     * @notice Deactivate emergency mode
     */
    function deactivateEmergency() external onlyRole(DEFAULT_ADMIN_ROLE) {
        emergencyMode = false;
        emergencyActivatedTime = 0;
        emit EmergencyDeactivated();
    }

    /**
     * @notice Emergency withdrawal
     * @param token Token address
     * @param amount Amount to withdraw
     */
    function emergencyWithdraw(
        address token,
        uint256 amount
    ) external nonReentrant {
        if (msg.sender != guardian) revert InvalidRecipient();
        if (!emergencyMode) revert EmergencyOnly();
        if (block.timestamp < emergencyActivatedTime + EMERGENCY_TIMELOCK) {
            revert TimelockNotMet();
        }

        if (token == address(0)) {
            payable(guardian).sendValue(amount);
        } else {
            IERC20(token).safeTransfer(guardian, amount);
        }
    }

    /**
     * @notice Receive ETH
     */
    receive() external payable {
        metrics.totalIncome += msg.value;
    }

    /**
     * @notice Get transaction details
     * @param txId Transaction ID
     * @return Transaction details
     */
    function getTransaction(uint256 txId) external view returns (
        address proposer,
        address token,
        address recipient,
        uint256 amount,
        Category category,
        TransactionType txType,
        string memory description,
        uint256 timestamp,
        bool executed,
        uint256 approvals
    ) {
        Transaction storage tx = transactions[txId];
        return (
            tx.proposer,
            tx.token,
            tx.recipient,
            tx.amount,
            tx.category,
            tx.txType,
            tx.description,
            tx.timestamp,
            tx.executed,
            tx.approvals
        );
    }

    /**
     * @notice Get budget details for a category
     * @param category Budget category
     * @return allocated Allocated amount
     * @return spent Spent amount
     * @return limit Spending limit
     * @return remaining Remaining budget
     */
    function getBudget(Category category) external view returns (
        uint256 allocated,
        uint256 spent,
        uint256 limit,
        uint256 remaining
    ) {
        Budget storage budget = budgets[category];
        allocated = budget.allocated;
        spent = budget.spent;
        limit = budget.limit;
        remaining = limit > spent ? limit - spent : 0;
    }

    /**
     * @notice Get treasury balance
     * @param token Token address (address(0) for ETH)
     * @return Balance
     */
    function getBalance(address token) external view returns (uint256) {
        if (token == address(0)) {
            return address(this).balance;
        }
        return IERC20(token).balanceOf(address(this));
    }

    /**
     * @notice Check daily spending limit
     * @param amount Amount to spend
     */
    function _checkDailyLimit(uint256 amount) private {
        if (block.timestamp >= lastResetTime + 1 days) {
            dailySpent = 0;
            lastResetTime = block.timestamp;
        }

        if (dailySpent + amount > dailyLimit) {
            revert DailyLimitExceeded();
        }

        dailySpent += amount;
    }

    /**
     * @notice Initialize default budgets
     */
    function _initializeBudgets() private {
        budgets[Category.Development] = Budget(0, 0, 100 * 10**8, true);
        budgets[Category.Marketing] = Budget(0, 0, 50 * 10**8, true);
        budgets[Category.Operations] = Budget(0, 0, 30 * 10**8, true);
        budgets[Category.Insurance] = Budget(0, 0, 20 * 10**8, true);
        budgets[Category.Reserve] = Budget(0, 0, type(uint256).max, true);
    }
}