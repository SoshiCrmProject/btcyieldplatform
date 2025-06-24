// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Snapshot.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/**
 * @title BTCYToken
 * @notice Governance token for the BTCYield platform
 * @dev ERC20 token with voting, snapshot, and vesting capabilities
 */
contract BTCYToken is 
    ERC20, 
    ERC20Burnable, 
    ERC20Snapshot, 
    AccessControl, 
    Pausable, 
    ERC20Permit, 
    ERC20Votes 
{
    // Role definitions
    bytes32 public constant SNAPSHOT_ROLE = keccak256("SNAPSHOT_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant VESTING_ROLE = keccak256("VESTING_ROLE");

    // Token constants
    uint256 public constant MAX_SUPPLY = 1_000_000_000 * 10**18; // 1 billion tokens
    uint256 public constant INITIAL_SUPPLY = 150_000_000 * 10**18; // 150 million initial

    // Vesting
    struct VestingSchedule {
        uint256 totalAmount;
        uint256 releasedAmount;
        uint256 startTime;
        uint256 cliffDuration;
        uint256 vestingDuration;
        bool revocable;
        bool revoked;
    }

    mapping(address => VestingSchedule[]) public vestingSchedules;
    mapping(address => uint256) public vestingBalances;
    uint256 public totalVesting;

    // Events
    event VestingScheduleCreated(
        address indexed beneficiary,
        uint256 amount,
        uint256 startTime,
        uint256 cliffDuration,
        uint256 vestingDuration
    );
    event VestingReleased(address indexed beneficiary, uint256 amount);
    event VestingRevoked(address indexed beneficiary, uint256 refundAmount);

    // Errors
    error MaxSupplyExceeded();
    error InvalidVestingSchedule();
    error NoVestingSchedule();
    error VestingNotRevocable();
    error AlreadyRevoked();
    error NotEnoughVestedTokens();
    error TransferRestrictedForVesting();

    /**
     * @notice Constructor for BTCYToken
     * @param _treasury Address to receive initial supply
     */
    constructor(address _treasury) 
        ERC20("BTCYield", "BTCY") 
        ERC20Permit("BTCYield") 
    {
        require(_treasury != address(0), "Treasury cannot be zero address");

        // Grant roles
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(SNAPSHOT_ROLE, msg.sender);
        _grantRole(PAUSER_ROLE, msg.sender);
        _grantRole(MINTER_ROLE, msg.sender);
        _grantRole(VESTING_ROLE, msg.sender);

        // Mint initial supply to treasury
        _mint(_treasury, INITIAL_SUPPLY);
    }

    /**
     * @notice Create a vesting schedule for a beneficiary
     * @param beneficiary Address of the beneficiary
     * @param amount Total amount to vest
     * @param startTime Start time of vesting
     * @param cliffDuration Cliff period in seconds
     * @param vestingDuration Total vesting period in seconds
     * @param revocable Whether the vesting can be revoked
     */
    function createVestingSchedule(
        address beneficiary,
        uint256 amount,
        uint256 startTime,
        uint256 cliffDuration,
        uint256 vestingDuration,
        bool revocable
    ) external onlyRole(VESTING_ROLE) {
        if (beneficiary == address(0) || amount == 0 || vestingDuration == 0) {
            revert InvalidVestingSchedule();
        }
        if (totalSupply() + amount > MAX_SUPPLY) {
            revert MaxSupplyExceeded();
        }

        VestingSchedule memory schedule = VestingSchedule({
            totalAmount: amount,
            releasedAmount: 0,
            startTime: startTime == 0 ? block.timestamp : startTime,
            cliffDuration: cliffDuration,
            vestingDuration: vestingDuration,
            revocable: revocable,
            revoked: false
        });

        vestingSchedules[beneficiary].push(schedule);
        vestingBalances[beneficiary] += amount;
        totalVesting += amount;

        // Mint tokens to this contract for vesting
        _mint(address(this), amount);

        emit VestingScheduleCreated(
            beneficiary,
            amount,
            schedule.startTime,
            cliffDuration,
            vestingDuration
        );
    }

    /**
     * @notice Release vested tokens for a beneficiary
     * @param beneficiary Address of the beneficiary
     * @param scheduleIndex Index of the vesting schedule
     */
    function releaseVestedTokens(address beneficiary, uint256 scheduleIndex) external {
        if (scheduleIndex >= vestingSchedules[beneficiary].length) {
            revert NoVestingSchedule();
        }

        VestingSchedule storage schedule = vestingSchedules[beneficiary][scheduleIndex];
        if (schedule.revoked) {
            revert AlreadyRevoked();
        }

        uint256 vestedAmount = _calculateVestedAmount(schedule);
        uint256 releasableAmount = vestedAmount - schedule.releasedAmount;

        if (releasableAmount == 0) {
            revert NotEnoughVestedTokens();
        }

        schedule.releasedAmount += releasableAmount;
        vestingBalances[beneficiary] -= releasableAmount;
        totalVesting -= releasableAmount;

        _transfer(address(this), beneficiary, releasableAmount);

        emit VestingReleased(beneficiary, releasableAmount);
    }

    /**
     * @notice Revoke a vesting schedule
     * @param beneficiary Address of the beneficiary
     * @param scheduleIndex Index of the vesting schedule
     */
    function revokeVesting(address beneficiary, uint256 scheduleIndex) 
        external 
        onlyRole(VESTING_ROLE) 
    {
        if (scheduleIndex >= vestingSchedules[beneficiary].length) {
            revert NoVestingSchedule();
        }

        VestingSchedule storage schedule = vestingSchedules[beneficiary][scheduleIndex];
        
        if (!schedule.revocable) {
            revert VestingNotRevocable();
        }
        if (schedule.revoked) {
            revert AlreadyRevoked();
        }

        uint256 vestedAmount = _calculateVestedAmount(schedule);
        uint256 unvestedAmount = schedule.totalAmount - vestedAmount;
        
        schedule.revoked = true;
        
        if (vestedAmount > schedule.releasedAmount) {
            uint256 releasableAmount = vestedAmount - schedule.releasedAmount;
            schedule.releasedAmount = vestedAmount;
            vestingBalances[beneficiary] -= releasableAmount;
            totalVesting -= releasableAmount;
            _transfer(address(this), beneficiary, releasableAmount);
        }

        if (unvestedAmount > 0) {
            vestingBalances[beneficiary] -= unvestedAmount;
            totalVesting -= unvestedAmount;
            _burn(address(this), unvestedAmount);
        }

        emit VestingRevoked(beneficiary, unvestedAmount);
    }

    /**
     * @notice Calculate vested amount for a schedule
     * @param schedule Vesting schedule
     * @return Vested amount
     */
    function _calculateVestedAmount(VestingSchedule memory schedule) 
        private 
        view 
        returns (uint256) 
    {
        if (schedule.revoked) {
            return schedule.releasedAmount;
        }

        if (block.timestamp < schedule.startTime + schedule.cliffDuration) {
            return 0;
        }

        if (block.timestamp >= schedule.startTime + schedule.vestingDuration) {
            return schedule.totalAmount;
        }

        uint256 timeFromStart = block.timestamp - schedule.startTime;
        uint256 vestedAmount = (schedule.totalAmount * timeFromStart) / schedule.vestingDuration;
        
        return vestedAmount;
    }

    /**
     * @notice Get vesting schedule details
     * @param beneficiary Address of the beneficiary
     * @param scheduleIndex Index of the vesting schedule
     * @return Vesting schedule details
     */
    function getVestingSchedule(address beneficiary, uint256 scheduleIndex)
        external
        view
        returns (VestingSchedule memory)
    {
        if (scheduleIndex >= vestingSchedules[beneficiary].length) {
            revert NoVestingSchedule();
        }
        return vestingSchedules[beneficiary][scheduleIndex];
    }

    /**
     * @notice Get vested amount for a beneficiary
     * @param beneficiary Address of the beneficiary
     * @param scheduleIndex Index of the vesting schedule
     * @return vestedAmount Amount vested
     * @return releasableAmount Amount that can be released
     */
    function getVestedAmount(address beneficiary, uint256 scheduleIndex)
        external
        view
        returns (uint256 vestedAmount, uint256 releasableAmount)
    {
        if (scheduleIndex >= vestingSchedules[beneficiary].length) {
            revert NoVestingSchedule();
        }

        VestingSchedule memory schedule = vestingSchedules[beneficiary][scheduleIndex];
        vestedAmount = _calculateVestedAmount(schedule);
        releasableAmount = vestedAmount - schedule.releasedAmount;
    }

    /**
     * @notice Get number of vesting schedules for a beneficiary
     * @param beneficiary Address of the beneficiary
     * @return Number of vesting schedules
     */
    function getVestingScheduleCount(address beneficiary) external view returns (uint256) {
        return vestingSchedules[beneficiary].length;
    }

    /**
     * @notice Mint new tokens
     * @param to Address to mint to
     * @param amount Amount to mint
     */
    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) {
        if (totalSupply() + amount > MAX_SUPPLY) {
            revert MaxSupplyExceeded();
        }
        _mint(to, amount);
    }

    /**
     * @notice Create a snapshot
     * @return Snapshot ID
     */
    function snapshot() external onlyRole(SNAPSHOT_ROLE) returns (uint256) {
        return _snapshot();
    }

    /**
     * @notice Pause token transfers
     */
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /**
     * @notice Unpause token transfers
     */
    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    /**
     * @notice Hook that is called before any transfer of tokens
     * @param from Address tokens are transferred from
     * @param to Address tokens are transferred to
     * @param amount Amount of tokens transferred
     */
    function _beforeTokenTransfer(
        address from,
        address to,
        uint256 amount
    ) internal override(ERC20, ERC20Snapshot) whenNotPaused {
        // Prevent transfer of unvested tokens
        if (from != address(0) && from != address(this)) {
            uint256 vestingBalance = vestingBalances[from];
            if (vestingBalance > 0) {
                uint256 availableBalance = balanceOf(from) - vestingBalance;
                if (amount > availableBalance) {
                    revert TransferRestrictedForVesting();
                }
            }
        }

        super._beforeTokenTransfer(from, to, amount);
    }

    /**
     * @notice Hook that is called after any transfer of tokens
     * @param from Address tokens are transferred from
     * @param to Address tokens are transferred to
     * @param amount Amount of tokens transferred
     */
    function _afterTokenTransfer(
        address from,
        address to,
        uint256 amount
    ) internal override(ERC20, ERC20Votes) {
        super._afterTokenTransfer(from, to, amount);
    }

    /**
     * @notice Internal mint function
     * @param to Address to mint to
     * @param amount Amount to mint
     */
    function _mint(address to, uint256 amount) internal override(ERC20, ERC20Votes) {
        super._mint(to, amount);
    }

    /**
     * @notice Internal burn function
     * @param account Address to burn from
     * @param amount Amount to burn
     */
    function _burn(address account, uint256 amount) internal override(ERC20, ERC20Votes) {
        super._burn(account, amount);
    }
}