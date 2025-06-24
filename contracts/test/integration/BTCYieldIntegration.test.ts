// test/integration/BTCYieldIntegration.test.ts
import { expect } from "chai";
import { ethers, upgrades, network } from "hardhat";
import { SignerWithAddress } from "@nomiclabs/hardhat-ethers/signers";
import { 
  BTCStakingVault,
  LiquidStakingToken,
  BTCYToken,
  Treasury,
  InsuranceFund,
  YieldDistributor,
  EmergencyModule,
  LendingStrategy,
  ArbitrageStrategy,
  MockBTC,
  BTCYieldGovernor,
  TimelockController
} from "../../typechain-types";
import { BigNumber } from "ethers";

describe("BTCYield Integration Tests", function () {
  // Contracts
  let vault: BTCStakingVault;
  let stBTC: LiquidStakingToken;
  let btcToken: MockBTC;
  let btcyToken: BTCYToken;
  let treasury: Treasury;
  let insuranceFund: InsuranceFund;
  let yieldDistributor: YieldDistributor;
  let emergencyModule: EmergencyModule;
  let lendingStrategy: LendingStrategy;
  let arbitrageStrategy: ArbitrageStrategy;
  let governor: BTCYieldGovernor;
  let timelock: TimelockController;

  // Signers
  let owner: SignerWithAddress;
  let user1: SignerWithAddress;
  let user2: SignerWithAddress;
  let user3: SignerWithAddress;
  let strategist: SignerWithAddress;
  let guardian: SignerWithAddress;
  let treasuryWallet: SignerWithAddress;
  let insuranceWallet: SignerWithAddress;

  // Constants
  const INITIAL_SUPPLY = ethers.utils.parseUnits("1000", 8); // 1000 BTC
  const STAKE_AMOUNT = ethers.utils.parseUnits("10", 8); // 10 BTC
  const YIELD_AMOUNT = ethers.utils.parseUnits("1", 8); // 1 BTC yield
  
  async function deployContracts() {
    [owner, user1, user2, user3, strategist, guardian, treasuryWallet, insuranceWallet] = 
      await ethers.getSigners();

    // Deploy Mock BTC
    const MockBTC = await ethers.getContractFactory("MockBTC");
    btcToken = await MockBTC.deploy("Mock Bitcoin", "mBTC");
    await btcToken.deployed();

    // Deploy BTCY Token
    const BTCYToken = await ethers.getContractFactory("BTCYToken");
    btcyToken = await BTCYToken.deploy(treasuryWallet.address);
    await btcyToken.deployed();

    // Deploy Liquid Staking Token
    const LiquidStakingToken = await ethers.getContractFactory("LiquidStakingToken");
    stBTC = await upgrades.deployProxy(
      LiquidStakingToken,
      ["Staked BTC", "stBTC", owner.address],
      { initializer: "initialize", kind: "uups" }
    ) as LiquidStakingToken;
    await stBTC.deployed();

    // Deploy Insurance Fund
    const InsuranceFund = await ethers.getContractFactory("InsuranceFund");
    insuranceFund = await InsuranceFund.deploy(btcToken.address, owner.address);
    await insuranceFund.deployed();

    // Deploy Treasury
    const Treasury = await ethers.getContractFactory("Treasury");
    treasury = await Treasury.deploy(guardian.address, 2, ethers.utils.parseUnits("100", 8));
    await treasury.deployed();

    // Deploy Staking Vault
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
    await vault.deployed();

    // Update stBTC vault
    await stBTC.setStakingVault(vault.address);

    // Deploy Yield Distributor
    const YieldDistributor = await ethers.getContractFactory("YieldDistributor");
    yieldDistributor = await YieldDistributor.deploy(
      btcToken.address,
      vault.address,
      treasury.address
    );
    await yieldDistributor.deployed();

    // Deploy Emergency Module
    const EmergencyModule = await ethers.getContractFactory("EmergencyModule");
    emergencyModule = await EmergencyModule.deploy();
    await emergencyModule.deployed();

    // Deploy Strategies
    const LendingStrategy = await ethers.getContractFactory("LendingStrategy");
    lendingStrategy = await LendingStrategy.deploy(
      vault.address,
      btcToken.address,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero
    );
    await lendingStrategy.deployed();

    const ArbitrageStrategy = await ethers.getContractFactory("ArbitrageStrategy");
    arbitrageStrategy = await ArbitrageStrategy.deploy(vault.address, btcToken.address);
    await arbitrageStrategy.deployed();

    // Deploy Timelock
    const Timelock = await ethers.getContractFactory("TimelockController");
    timelock = await Timelock.deploy(
      172800, // 2 days
      [owner.address],
      [owner.address],
      owner.address
    );
    await timelock.deployed();

    // Deploy Governor
    const Governor = await ethers.getContractFactory("BTCYieldGovernor");
    governor = await Governor.deploy(
      btcyToken.address,
      timelock.address,
      4,
      50400,
      ethers.utils.parseEther("100000")
    );
    await governor.deployed();

    // Setup roles and configurations
    await setupRolesAndConfigs();
    
    // Mint tokens to users
    await setupInitialBalances();
  }

  async function setupRolesAndConfigs() {
    // Vault roles
    const STRATEGIST_ROLE = await vault.STRATEGIST_ROLE();
    const GUARDIAN_ROLE = await vault.GUARDIAN_ROLE();
    await vault.grantRole(STRATEGIST_ROLE, strategist.address);
    await vault.grantRole(GUARDIAN_ROLE, guardian.address);

    // Treasury roles
    const TREASURER_ROLE = await treasury.TREASURER_ROLE();
    const OPERATOR_ROLE = await treasury.OPERATOR_ROLE();
    await treasury.grantRole(TREASURER_ROLE, owner.address);
    await treasury.grantRole(OPERATOR_ROLE, strategist.address);

    // Whitelist recipients
    await treasury.setRecipientWhitelist(vault.address, true);
    await treasury.setRecipientWhitelist(yieldDistributor.address, true);
    await treasury.setTokenApproval(btcToken.address, true);

    // Emergency module setup
    await emergencyModule.registerComponent(vault.address, "Staking Vault", true, true);
    await emergencyModule.registerComponent(treasury.address, "Treasury", true, false);
    await emergencyModule.registerComponent(lendingStrategy.address, "Lending Strategy", true, false);

    // Add strategies to vault
    await vault.addStrategy(lendingStrategy.address, 7000); // 70%
    await vault.addStrategy(arbitrageStrategy.address, 3000); // 30%

    // Setup yield distribution
    await yieldDistributor.addRecipient(treasuryWallet.address, 5000, "Treasury"); // 50%
    await yieldDistributor.addRecipient(insuranceWallet.address, 2000, "Insurance"); // 20%
    await yieldDistributor.addRecipient(owner.address, 3000, "Team"); // 30%

    // Timelock setup
    const PROPOSER_ROLE = await timelock.PROPOSER_ROLE();
    const EXECUTOR_ROLE = await timelock.EXECUTOR_ROLE();
    await timelock.grantRole(PROPOSER_ROLE, governor.address);
    await timelock.grantRole(EXECUTOR_ROLE, ethers.constants.AddressZero);
  }

  async function setupInitialBalances() {
    // Mint BTC to users
    await btcToken.mint(user1.address, INITIAL_SUPPLY);
    await btcToken.mint(user2.address, INITIAL_SUPPLY);
    await btcToken.mint(user3.address, INITIAL_SUPPLY);
    await btcToken.mint(strategist.address, INITIAL_SUPPLY);

    // Mint BTCY for governance
    await btcyToken.mint(user1.address, ethers.utils.parseEther("100000"));
    await btcyToken.mint(user2.address, ethers.utils.parseEther("100000"));
    await btcyToken.mint(user3.address, ethers.utils.parseEther("100000"));

    // Approve vault for all users
    await btcToken.connect(user1).approve(vault.address, ethers.constants.MaxUint256);
    await btcToken.connect(user2).approve(vault.address, ethers.constants.MaxUint256);
    await btcToken.connect(user3).approve(vault.address, ethers.constants.MaxUint256);
  }

  before(async function () {
    await deployContracts();
  });

  describe("End-to-End User Flow", function () {
    it("Should complete full staking and yield generation cycle", async function () {
      // 1. Users stake BTC
      await vault.connect(user1).stake(STAKE_AMOUNT);
      await vault.connect(user2).stake(STAKE_AMOUNT);
      await vault.connect(user3).stake(STAKE_AMOUNT.mul(2)); // Double stake

      // Verify staking
      expect(await vault.totalStaked()).to.equal(STAKE_AMOUNT.mul(4));
      expect(await stBTC.balanceOf(user1.address)).to.equal(STAKE_AMOUNT);
      expect(await stBTC.balanceOf(user3.address)).to.equal(STAKE_AMOUNT.mul(2));

      // 2. Simulate yield generation
      await btcToken.mint(vault.address, YIELD_AMOUNT);

      // 3. Harvest yields
      await vault.connect(strategist).harvest();

      // 4. Check yield distribution
      const user1Rewards = await vault.pendingRewards(user1.address);
      const user3Rewards = await vault.pendingRewards(user3.address);
      
      // User3 should have 2x rewards of user1
      expect(user3Rewards).to.be.closeTo(user1Rewards.mul(2), ethers.utils.parseUnits("0.001", 8));

      // 5. User compounds rewards
      await vault.connect(user1).compound();
      const user1Info = await vault.getUserInfo(user1.address);
      expect(user1Info.stakedAmount).to.be.gt(STAKE_AMOUNT);

      // 6. User requests unstake
      await vault.connect(user2).requestUnstake(user1Info.shares);
      
      // 7. Fast forward time
      await network.provider.send("hardhat_mine", ["0xc480"]); // Mine 50400 blocks

      // 8. Execute unstake
      const balanceBefore = await btcToken.balanceOf(user2.address);
      await vault.connect(user2).executeUnstake();
      const balanceAfter = await btcToken.balanceOf(user2.address);
      
      expect(balanceAfter).to.be.gt(balanceBefore);
    });
  });

  describe("Insurance Fund Integration", function () {
    it("Should handle insurance claims properly", async function () {
      // Fund insurance
      await btcToken.mint(insuranceFund.address, ethers.utils.parseUnits("100", 8));
      await insuranceFund.deposit(ethers.utils.parseUnits("100", 8));

      // Submit claim
      const claimAmount = ethers.utils.parseUnits("5", 8);
      const lossAmount = ethers.utils.parseUnits("10", 8);
      
      await insuranceFund.connect(user1).submitClaim(
        lossAmount,
        claimAmount,
        "Smart contract exploit",
        ethers.utils.keccak256(ethers.utils.toUtf8Bytes("evidence"))
      );

      // Approve claim (requires multiple assessors in production)
      const CLAIMS_ASSESSOR_ROLE = await insuranceFund.CLAIMS_ASSESSOR_ROLE();
      await insuranceFund.grantRole(CLAIMS_ASSESSOR_ROLE, owner.address);
      await insuranceFund.grantRole(CLAIMS_ASSESSOR_ROLE, strategist.address);
      await insuranceFund.grantRole(CLAIMS_ASSESSOR_ROLE, guardian.address);

      await insuranceFund.connect(owner).voteClaim(1, true);
      await insuranceFund.connect(strategist).voteClaim(1, true);
      await insuranceFund.connect(guardian).voteClaim(1, true);

      // Execute payout
      const userBalanceBefore = await btcToken.balanceOf(user1.address);
      await insuranceFund.connect(user1).executePayout(1);
      const userBalanceAfter = await btcToken.balanceOf(user1.address);

      expect(userBalanceAfter.sub(userBalanceBefore)).to.be.gt(0);
    });
  });

  describe("Yield Distribution", function () {
    it("Should distribute yields to multiple recipients", async function () {
      // Send yield to distributor
      const yieldAmount = ethers.utils.parseUnits("10", 8);
      await btcToken.mint(yieldDistributor.address, yieldAmount);

      // Record balances before
      const treasuryBefore = await btcToken.balanceOf(treasuryWallet.address);
      const insuranceBefore = await btcToken.balanceOf(insuranceWallet.address);
      const teamBefore = await btcToken.balanceOf(owner.address);

      // Distribute yield
      await yieldDistributor.distributeYield();

      // Check distributions
      const treasuryAfter = await btcToken.balanceOf(treasuryWallet.address);
      const insuranceAfter = await btcToken.balanceOf(insuranceWallet.address);
      const teamAfter = await btcToken.balanceOf(owner.address);

      expect(treasuryAfter.sub(treasuryBefore)).to.equal(yieldAmount.mul(5000).div(10000));
      expect(insuranceAfter.sub(insuranceBefore)).to.equal(yieldAmount.mul(2000).div(10000));
      expect(teamAfter.sub(teamBefore)).to.equal(yieldAmount.mul(3000).div(10000));
    });
  });

  describe("Emergency Procedures", function () {
    it("Should handle emergency pause and recovery", async function () {
      // Trigger emergency
      await emergencyModule.connect(guardian).triggerEmergency(
        0, // SecurityBreach
        "Potential security vulnerability detected"
      );

      // Verify paused state
      expect(await vault.paused()).to.be.true;

      // Try to stake (should fail)
      await expect(vault.connect(user1).stake(STAKE_AMOUNT))
        .to.be.revertedWith("Pausable: paused");

      // Initiate recovery
      await emergencyModule.connect(owner).initiateRecovery();

      // Wait for recovery period
      await network.provider.send("evm_increaseTime", [3600]); // 1 hour
      await network.provider.send("evm_mine");

      // Complete recovery
      await emergencyModule.connect(owner).completeRecovery();

      // Verify normal operations resumed
      await vault.connect(user1).stake(STAKE_AMOUNT);
      expect(await vault.totalStaked()).to.be.gt(0);
    });
  });

  describe("Governance Integration", function () {
    it("Should execute governance proposal", async function () {
      // Delegate votes
      await btcyToken.connect(user1).delegate(user1.address);
      await btcyToken.connect(user2).delegate(user1.address);

      // Create proposal to update protocol fee
      const newFee = 300; // 3%
      const targets = [vault.address];
      const values = [0];
      const calldatas = [
        vault.interface.encodeFunctionData("setProtocolFee", [newFee])
      ];
      const description = "Update protocol fee to 3%";

      // Propose
      await governor.connect(user1).propose(targets, values, calldatas, description);
      const proposalId = await governor.proposalCount();

      // Mine blocks to reach voting period
      await network.provider.send("hardhat_mine", ["0x5"]); // Mine 5 blocks

      // Vote
      await governor.connect(user1).castVote(proposalId, 1); // For

      // Mine blocks to end voting
      await network.provider.send("hardhat_mine", ["0xc480"]); // Mine 50400 blocks

      // Queue
      const descriptionHash = ethers.utils.keccak256(ethers.utils.toUtf8Bytes(description));
      await governor.queue(targets, values, calldatas, descriptionHash);

      // Wait for timelock
      await network.provider.send("evm_increaseTime", [172800]); // 2 days
      await network.provider.send("evm_mine");

      // Execute
      await governor.execute(targets, values, calldatas, descriptionHash);

      // Verify change
      expect(await vault.protocolFeeBps()).to.equal(newFee);
    });
  });

  describe("Treasury Operations", function () {
    it("Should handle treasury transactions with multi-sig", async function () {
      // Fund treasury
      await btcToken.mint(treasury.address, ethers.utils.parseUnits("100", 8));

      // Create transaction proposal
      const amount = ethers.utils.parseUnits("10", 8);
      const txId = await treasury.connect(strategist).proposeTransaction(
        btcToken.address,
        vault.address,
        amount,
        0, // Development category
        0, // Transfer type
        "Fund development operations",
        "0x"
      );

      // Get transaction ID from events
      const receipt = await txId.wait();
      const event = receipt.events?.find(e => e.event === "TransactionProposed");
      const transactionId = event?.args?.txId;

      // Approve transaction (need 2 approvals)
      await treasury.connect(owner).approveTransaction(transactionId);
      
      // Wait for execution delay
      await network.provider.send("evm_increaseTime", [3600]); // 1 hour
      await network.provider.send("evm_mine");

      // Second approval triggers execution
      const vaultBalanceBefore = await btcToken.balanceOf(vault.address);
      await treasury.connect(treasuryWallet).approveTransaction(transactionId);
      const vaultBalanceAfter = await btcToken.balanceOf(vault.address);

      expect(vaultBalanceAfter.sub(vaultBalanceBefore)).to.equal(amount);
    });
  });

  describe("Strategy Management", function () {
    it("Should rebalance between strategies", async function () {
      // Update strategy allocations
      await vault.updateStrategyAllocation(lendingStrategy.address, 5000); // 50%
      await vault.updateStrategyAllocation(arbitrageStrategy.address, 5000); // 50%

      // Trigger rebalance
      await vault.connect(strategist).rebalance();

      // Verify allocations updated
      const lendingInfo = await vault.getStrategyInfo(lendingStrategy.address);
      const arbInfo = await vault.getStrategyInfo(arbitrageStrategy.address);
      
      expect(lendingInfo.allocation).to.equal(5000);
      expect(arbInfo.allocation).to.equal(5000);
    });
  });

  describe("Performance Metrics", function () {
    it("Should track system metrics correctly", async function () {
      // Get initial metrics
      const initialTVL = await vault.totalStaked();
      const initialUsers = 3; // user1, user2, user3 staked

      // Generate more activity
      await vault.connect(strategist).stake(STAKE_AMOUNT);
      await btcToken.mint(vault.address, YIELD_AMOUNT.mul(2));
      await vault.connect(strategist).harvest();

      // Check updated metrics
      const finalTVL = await vault.totalStaked();
      expect(finalTVL).to.be.gt(initialTVL);

      // Check insurance fund metrics
      const insuranceMetrics = await insuranceFund.getMetrics();
      expect(insuranceMetrics.totalClaims).to.equal(1); // From previous test

      // Check yield distributor metrics
      const pendingYield = await yieldDistributor.getPendingYield();
      expect(pendingYield).to.be.gte(0);
    });
  });

  describe("Edge Cases and Error Handling", function () {
    it("Should handle zero stakes gracefully", async function () {
      await expect(vault.connect(user1).stake(0))
        .to.be.revertedWith("ZeroAmount");
    });

    it("Should prevent double claiming", async function () {
      // User tries to compound with no rewards
      const user4 = (await ethers.getSigners())[7];
      await btcToken.mint(user4.address, STAKE_AMOUNT);
      await btcToken.connect(user4).approve(vault.address, STAKE_AMOUNT);
      await vault.connect(user4).stake(STAKE_AMOUNT);
      
      await vault.connect(user4).compound(); // Should work even with 0 rewards
      
      const info = await vault.getUserInfo(user4.address);
      expect(info.pendingRewards).to.equal(0);
    });

    it("Should handle strategy failures gracefully", async function () {
      // Remove all funds from strategy
      await lendingStrategy.connect(owner).emergencyWithdraw();
      
      // Harvest should still work
      await expect(vault.connect(strategist).harvest())
        .to.not.be.reverted;
    });
  });
});