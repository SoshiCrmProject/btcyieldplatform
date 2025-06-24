// test/security/SecurityTests.test.ts
import { expect } from "chai";
import { ethers, upgrades } from "hardhat";
import { SignerWithAddress } from "@nomiclabs/hardhat-ethers/signers";
import { 
  BTCStakingVault,
  LiquidStakingToken,
  MockBTC,
  Treasury,
  InsuranceFund
} from "../../typechain-types";
import { BigNumber } from "ethers";

describe("Security Tests", function () {
  let vault: BTCStakingVault;
  let stBTC: LiquidStakingToken;
  let btcToken: MockBTC;
  let treasury: Treasury;
  let insuranceFund: InsuranceFund;

  let owner: SignerWithAddress;
  let attacker: SignerWithAddress;
  let user: SignerWithAddress;
  let guardian: SignerWithAddress;

  const INITIAL_BALANCE = ethers.utils.parseUnits("100", 8);
  const STAKE_AMOUNT = ethers.utils.parseUnits("10", 8);

  beforeEach(async function () {
    [owner, attacker, user, guardian] = await ethers.getSigners();

    // Deploy contracts
    const MockBTC = await ethers.getContractFactory("MockBTC");
    btcToken = await MockBTC.deploy("Mock Bitcoin", "mBTC");

    const LiquidStakingToken = await ethers.getContractFactory("LiquidStakingToken");
    stBTC = await upgrades.deployProxy(
      LiquidStakingToken,
      ["Staked BTC", "stBTC", owner.address],
      { initializer: "initialize", kind: "uups" }
    ) as LiquidStakingToken;

    const Treasury = await ethers.getContractFactory("Treasury");
    treasury = await Treasury.deploy(guardian.address, 2, ethers.utils.parseUnits("100", 8));

    const InsuranceFund = await ethers.getContractFactory("InsuranceFund");
    insuranceFund = await InsuranceFund.deploy(btcToken.address, owner.address);

    const BTCStakingVault = await ethers.getContractFactory("BTCStakingVault");
    vault = await upgrades.deployProxy(
      BTCStakingVault,
      [
        btcToken.address,
        stBTC.address,
        treasury.address,
        insuranceFund.address
      ],
      { initializer: "initialize", kind: "uups" }
    ) as BTCStakingVault;

    await stBTC.setStakingVault(vault.address);

    // Setup initial balances
    await btcToken.mint(attacker.address, INITIAL_BALANCE);
    await btcToken.mint(user.address, INITIAL_BALANCE);
    await btcToken.connect(attacker).approve(vault.address, ethers.constants.MaxUint256);
    await btcToken.connect(user).approve(vault.address, ethers.constants.MaxUint256);
  });

  describe("Reentrancy Protection", function () {
    it("Should prevent reentrancy in stake function", async function () {
      // Deploy malicious contract
      const ReentrancyAttacker = await ethers.getContractFactory("ReentrancyAttacker");
      const attackContract = await ReentrancyAttacker.deploy(vault.address, btcToken.address);
      
      await btcToken.mint(attackContract.address, STAKE_AMOUNT);
      await btcToken.connect(owner).approve(attackContract.address, STAKE_AMOUNT);

      // Attempt reentrancy attack
      await expect(attackContract.attack())
        .to.be.revertedWith("ReentrancyGuard");
    });

    it("Should prevent reentrancy in unstake function", async function () {
      // First stake normally
      await vault.connect(user).stake(STAKE_AMOUNT);
      
      // Deploy malicious contract that tries to reenter during unstake
      const UnstakeReentrancyAttacker = await ethers.getContractFactory("UnstakeReentrancyAttacker");
      const attackContract = await UnstakeReentrancyAttacker.deploy(vault.address, stBTC.address);
      
      // Transfer stBTC to attacker contract
      await stBTC.connect(user).transfer(attackContract.address, await stBTC.balanceOf(user.address));

      // Attempt reentrancy attack
      await expect(attackContract.attack())
        .to.be.revertedWith("ReentrancyGuard");
    });
  });

  describe("Access Control", function () {
    it("Should prevent unauthorized role access", async function () {
      // Attacker tries to call admin functions
      await expect(vault.connect(attacker).setProtocolFee(500))
        .to.be.reverted;

      await expect(vault.connect(attacker).pause())
        .to.be.reverted;

      await expect(vault.connect(attacker).addStrategy(attacker.address, 5000))
        .to.be.reverted;
    });

    it("Should prevent unauthorized upgrades", async function () {
      // Deploy new implementation
      const BTCStakingVaultV2 = await ethers.getContractFactory("BTCStakingVault");
      const newImplementation = await BTCStakingVaultV2.deploy();

      // Attacker tries to upgrade
      await expect(
        upgrades.upgradeProxy(vault.address, BTCStakingVaultV2, { 
          call: { fn: "upgradeTo", args: [newImplementation.address] }
        })
      ).to.be.reverted;
    });

    it("Should enforce role hierarchy", async function () {
      const ADMIN_ROLE = await vault.ADMIN_ROLE();
      const STRATEGIST_ROLE = await vault.STRATEGIST_ROLE();

      // Grant strategist role to attacker
      await vault.grantRole(STRATEGIST_ROLE, attacker.address);

      // Strategist should not be able to grant admin role
      await expect(vault.connect(attacker).grantRole(ADMIN_ROLE, attacker.address))
        .to.be.reverted;
    });
  });

  describe("Integer Overflow/Underflow", function () {
    it("Should handle maximum stake amounts safely", async function () {
      const maxUint256 = ethers.constants.MaxUint256;
      
      // Try to stake max uint256 (should fail due to balance)
      await expect(vault.connect(attacker).stake(maxUint256))
        .to.be.reverted;
    });

    it("Should prevent share calculation overflow", async function () {
      // Stake a large amount
      const largeAmount = ethers.utils.parseUnits("1000000", 8);
      await btcToken.mint(attacker.address, largeAmount);
      
      // This should not overflow
      await expect(vault.connect(attacker).stake(largeAmount))
        .to.not.be.reverted;
    });
  });

  describe("Front-Running Protection", function () {
    it("Should minimize front-running impact on staking", async function () {
      // User 1 stakes
      await vault.connect(user).stake(STAKE_AMOUNT);

      // Attacker sees pending transaction and tries to front-run
      await vault.connect(attacker).stake(STAKE_AMOUNT);

      // Simulate yield
      await btcToken.mint(vault.address, ethers.utils.parseUnits("1", 8));

      // Both users should get fair share based on their stake timing
      const userInfo = await vault.getUserInfo(user.address);
      const attackerInfo = await vault.getUserInfo(attacker.address);

      // Shares should be equal for equal stakes
      expect(userInfo.shares).to.equal(attackerInfo.shares);
    });
  });

  describe("Flash Loan Attack Protection", function () {
    it("Should prevent flash loan manipulation", async function () {
      // Simulate flash loan attack scenario
      const flashLoanAmount = ethers.utils.parseUnits("1000", 8);
      
      // Mint tokens to simulate flash loan
      await btcToken.mint(attacker.address, flashLoanAmount);
      
      // Attacker stakes with flash loan
      await vault.connect(attacker).stake(flashLoanAmount);
      
      // Try to manipulate share price by instant unstake
      const shares = (await vault.getUserInfo(attacker.address)).shares;
      
      // Instant unstake has penalty
      const balanceBefore = await btcToken.balanceOf(attacker.address);
      await vault.connect(attacker).unstake(shares);
      const balanceAfter = await btcToken.balanceOf(attacker.address);
      
      // Attacker should lose money due to penalty
      expect(balanceAfter.sub(balanceBefore)).to.be.lt(flashLoanAmount);
    });
  });

  describe("Price Manipulation", function () {
    it("Should prevent share price manipulation", async function () {
      // Initial stake
      await vault.connect(user).stake(STAKE_AMOUNT);
      
      // Attacker tries to manipulate by sending tokens directly
      const manipulationAmount = ethers.utils.parseUnits("100", 8);
      await btcToken.mint(vault.address, manipulationAmount);
      
      // New staker should not be affected by direct transfers
      const sharesBefore = await vault.amountToShare(STAKE_AMOUNT);
      await vault.connect(attacker).stake(STAKE_AMOUNT);
      const attackerShares = (await vault.getUserInfo(attacker.address)).shares;
      
      // Shares calculation should consider totalStaked, not balance
      expect(attackerShares).to.be.closeTo(sharesBefore, ethers.utils.parseUnits("0.1", 8));
    });
  });

  describe("Denial of Service", function () {
    it("Should prevent DoS through gas exhaustion", async function () {
      // Try to add many strategies (should hit limit)
      const maxStrategies = 20;
      
      for (let i = 0; i < maxStrategies; i++) {
        const MockStrategy = await ethers.getContractFactory("MockStrategy");
        const strategy = await MockStrategy.deploy(vault.address, btcToken.address);
        await vault.addStrategy(strategy.address, 100);
      }

      // Adding one more should fail
      const MockStrategy = await ethers.getContractFactory("MockStrategy");
      const extraStrategy = await MockStrategy.deploy(vault.address, btcToken.address);
      
      await expect(vault.addStrategy(extraStrategy.address, 100))
        .to.be.revertedWith("TooManyStrategies");
    });

    it("Should handle malicious token transfers", async function () {
      // Deploy malicious token that reverts on transfer
      const MaliciousToken = await ethers.getContractFactory("MaliciousToken");
      const malToken = await MaliciousToken.deploy();
      
      // Try to recover malicious token (should not affect normal operations)
      await expect(vault.recoverERC20(malToken.address, 100))
        .to.not.affect(async () => {
          // Normal operations should continue
          await vault.connect(user).stake(STAKE_AMOUNT);
        });
    });
  });

  describe("Emergency Procedures", function () {
    it("Should handle emergency pause correctly", async function () {
      const GUARDIAN_ROLE = await vault.GUARDIAN_ROLE();
      await vault.grantRole(GUARDIAN_ROLE, guardian.address);

      // Guardian pauses
      await vault.connect(guardian).pause();
      
      // All operations should be paused
      await expect(vault.connect(user).stake(STAKE_AMOUNT))
        .to.be.revertedWith("Pausable: paused");
      
      // Only admin can unpause
      await expect(vault.connect(guardian).unpause())
        .to.be.reverted;
      
      await vault.connect(owner).unpause();
      
      // Operations resume
      await expect(vault.connect(user).stake(STAKE_AMOUNT))
        .to.not.be.reverted;
    });

    it("Should handle emergency withdrawal securely", async function () {
      // User stakes
      await vault.connect(user).stake(STAKE_AMOUNT);
      
      // Enable emergency withdrawal for user
      await vault.setEmergencyWithdrawEnabled(user.address, true);
      
      // User can emergency withdraw
      await vault.connect(user).emergencyWithdraw();
      
      // User's stake should be zero
      const userInfo = await vault.getUserInfo(user.address);
      expect(userInfo.stakedAmount).to.equal(0);
      expect(userInfo.shares).to.equal(0);
    });
  });

  describe("Treasury Security", function () {
    it("Should enforce daily spending limits", async function () {
      // Fund treasury
      const fundAmount = ethers.utils.parseUnits("200", 8);
      await btcToken.mint(treasury.address, fundAmount);

      // Try to exceed daily limit
      const dailyLimit = await treasury.dailyLimit();
      
      await expect(
        treasury.proposeTransaction(
          btcToken.address,
          attacker.address,
          dailyLimit.add(1),
          0,
          0,
          "Exceeding daily limit",
          "0x"
        )
      ).to.be.revertedWith("DailyLimitExceeded");
    });

    it("Should require multi-sig for treasury operations", async function () {
      await btcToken.mint(treasury.address, ethers.utils.parseUnits("100", 8));
      
      const TREASURER_ROLE = await treasury.TREASURER_ROLE();
      await treasury.grantRole(TREASURER_ROLE, attacker.address);
      
      // Propose transaction
      const tx = await treasury.connect(attacker).proposeTransaction(
        btcToken.address,
        attacker.address,
        ethers.utils.parseUnits("10", 8),
        0,
        0,
        "Malicious withdrawal",
        "0x"
      );
      
      const receipt = await tx.wait();
      const txId = receipt.events?.[0].args?.txId;
      
      // Single approval should not execute
      await treasury.connect(attacker).approveTransaction(txId);
      
      // Transaction should not be executed yet
      const transaction = await treasury.getTransaction(txId);
      expect(transaction.executed).to.be.false;
    });
  });

  describe("Insurance Fund Security", function () {
    it("Should validate claim amounts", async function () {
      // Try to claim more than loss
      const lossAmount = ethers.utils.parseUnits("10", 8);
      const claimAmount = ethers.utils.parseUnits("20", 8);
      
      await expect(
        insuranceFund.connect(attacker).submitClaim(
          lossAmount,
          claimAmount,
          "Fraudulent claim",
          ethers.utils.keccak256(ethers.utils.toUtf8Bytes("fake"))
        )
      ).to.be.revertedWith("InvalidClaim");
    });

    it("Should enforce claim voting security", async function () {
      // Submit valid claim
      await insuranceFund.connect(user).submitClaim(
        ethers.utils.parseUnits("10", 8),
        ethers.utils.parseUnits("5", 8),
        "Legitimate claim",
        ethers.utils.keccak256(ethers.utils.toUtf8Bytes("evidence"))
      );
      
      // Non-assessor cannot vote
      await expect(insuranceFund.connect(attacker).voteClaim(1, true))
        .to.be.reverted;
      
      // Cannot vote twice
      const CLAIMS_ASSESSOR_ROLE = await insuranceFund.CLAIMS_ASSESSOR_ROLE();
      await insuranceFund.grantRole(CLAIMS_ASSESSOR_ROLE, owner.address);
      
      await insuranceFund.connect(owner).voteClaim(1, true);
      await expect(insuranceFund.connect(owner).voteClaim(1, true))
        .to.be.revertedWith("AlreadyVoted");
    });
  });

  describe("Upgrade Security", function () {
    it("Should maintain state after upgrade", async function () {
      // User stakes before upgrade
      await vault.connect(user).stake(STAKE_AMOUNT);
      const sharesBefore = (await vault.getUserInfo(user.address)).shares;
      
      // Deploy new implementation (same code for testing)
      const BTCStakingVaultV2 = await ethers.getContractFactory("BTCStakingVault");
      
      // Upgrade
      const upgraded = await upgrades.upgradeProxy(vault.address, BTCStakingVaultV2);
      
      // State should be maintained
      const sharesAfter = (await upgraded.getUserInfo(user.address)).shares;
      expect(sharesAfter).to.equal(sharesBefore);
    });

    it("Should prevent initialization of implementation contract", async function () {
      const BTCStakingVault = await ethers.getContractFactory("BTCStakingVault");
      const implementation = await BTCStakingVault.deploy();
      
      // Try to initialize implementation directly
      await expect(
        implementation.initialize(
          btcToken.address,
          stBTC.address,
          treasury.address,
          insuranceFund.address
        )
      ).to.be.revertedWith("Initializable: contract is already initialized");
    });
  });

  describe("Data Validation", function () {
    it("Should validate all input parameters", async function () {
      // Zero amount stake
      await expect(vault.connect(user).stake(0))
        .to.be.revertedWith("ZeroAmount");
      
      // Invalid strategy allocation
      const MockStrategy = await ethers.getContractFactory("MockStrategy");
      const strategy = await MockStrategy.deploy(vault.address, btcToken.address);
      
      await expect(vault.addStrategy(strategy.address, 10001))
        .to.be.revertedWith("InvalidAllocation");
      
      // Invalid fee update
      await expect(vault.setProtocolFee(10001))
        .to.be.revertedWith("InvalidFee");
    });
  });
});

// Mock contracts for testing
contract ReentrancyAttacker {
  BTCStakingVault public vault;
  IERC20 public token;
  
  constructor(address _vault, address _token) {
    vault = BTCStakingVault(_vault);
    token = IERC20(_token);
  }
  
  function attack() external {
    token.approve(address(vault), type(uint256).max);
    vault.stake(1e8);
  }
  
  // Callback that attempts reentrance
  receive() external payable {
    if (address(vault).balance > 0) {
      vault.stake(1e8);
    }
  }
}

contract UnstakeReentrancyAttacker {
  BTCStakingVault public vault;
  ILiquidStaking public stBTC;
  
  constructor(address _vault, address _stBTC) {
    vault = BTCStakingVault(_vault);
    stBTC = ILiquidStaking(_stBTC);
  }
  
  function attack() external {
    uint256 shares = stBTC.sharesOf(address(this));
    vault.unstake(shares);
  }
  
  receive() external payable {
    if (stBTC.balanceOf(address(this)) > 0) {
      vault.unstake(1);
    }
  }
}

contract MockStrategy {
  address public vault;
  address public want;
  
  constructor(address _vault, address _want) {
    vault = _vault;
    want = _want;
  }
}

contract MaliciousToken {
  function transfer(address, uint256) external pure returns (bool) {
    revert("Malicious revert");
  }
  
  function balanceOf(address) external pure returns (uint256) {
    return 100;
  }
}