// test/unit/BTCStakingVault.test.ts
import { expect } from "chai";
import { ethers, upgrades } from "hardhat";
import { SignerWithAddress } from "@nomiclabs/hardhat-ethers/signers";
import { 
  BTCStakingVault,
  LiquidStakingToken,
  MockBTC,
  LendingStrategy
} from "../../typechain-types";
import { BigNumber } from "ethers";

describe("BTCStakingVault", function () {
  let vault: BTCStakingVault;
  let stBTC: LiquidStakingToken;
  let btcToken: MockBTC;
  let strategy: LendingStrategy;
  
  let owner: SignerWithAddress;
  let user1: SignerWithAddress;
  let user2: SignerWithAddress;
  let treasury: SignerWithAddress;
  let insuranceFund: SignerWithAddress;
  let strategist: SignerWithAddress;
  let guardian: SignerWithAddress;

  const INITIAL_BALANCE = ethers.utils.parseUnits("100", 8); // 100 BTC
  const STAKE_AMOUNT = ethers.utils.parseUnits("10", 8); // 10 BTC
  const MIN_STAKE = ethers.utils.parseUnits("0.01", 8); // 0.01 BTC
  const MAX_STAKE = ethers.utils.parseUnits("1000", 8); // 1000 BTC

  beforeEach(async function () {
    [owner, user1, user2, treasury, insuranceFund, strategist, guardian] = await ethers.getSigners();

    // Deploy mock BTC token
    const MockBTC = await ethers.getContractFactory("MockBTC");
    btcToken = await MockBTC.deploy("Mock Bitcoin", "mBTC");
    await btcToken.deployed();

    // Deploy liquid staking token
    const LiquidStakingToken = await ethers.getContractFactory("LiquidStakingToken");
    stBTC = await upgrades.deployProxy(
      LiquidStakingToken,
      ["Staked BTC", "stBTC", owner.address],
      { initializer: "initialize", kind: "uups" }
    ) as LiquidStakingToken;
    await stBTC.deployed();

    // Deploy staking vault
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

    // Update stBTC vault address
    await stBTC.setStakingVault(vault.address);

    // Deploy strategy
    const LendingStrategy = await ethers.getContractFactory("LendingStrategy");
    strategy = await LendingStrategy.deploy(
      vault.address,
      btcToken.address,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero,
      ethers.constants.AddressZero
    );
    await strategy.deployed();

    // Setup roles
    const STRATEGIST_ROLE = await vault.STRATEGIST_ROLE();
    const GUARDIAN_ROLE = await vault.GUARDIAN_ROLE();
    await vault.grantRole(STRATEGIST_ROLE, strategist.address);
    await vault.grantRole(GUARDIAN_ROLE, guardian.address);

    // Mint tokens to users
    await btcToken.mint(user1.address, INITIAL_BALANCE);
    await btcToken.mint(user2.address, INITIAL_BALANCE);

    // Approve vault
    await btcToken.connect(user1).approve(vault.address, ethers.constants.MaxUint256);
    await btcToken.connect(user2).approve(vault.address, ethers.constants.MaxUint256);
  });

  describe("Initialization", function () {
    it("Should set correct initial parameters", async function () {
      expect(await vault.stakingToken()).to.equal(btcToken.address);
      expect(await vault.liquidStakingToken()).to.equal(stBTC.address);
      expect(await vault.treasury()).to.equal(treasury.address);
      expect(await vault.insuranceFund()).to.equal(insuranceFund.address);
      expect(await vault.protocolFeeBps()).to.equal(200); // 2%
      expect(await vault.performanceFeeBps()).to.equal(2000); // 20%
      expect(await vault.minStakeAmount()).to.equal(MIN_STAKE);
      expect(await vault.maxStakeAmount()).to.equal(MAX_STAKE);
      expect(await vault.unstakeDelayBlocks()).to.equal(50400); // ~7 days
    });

    it("Should not allow zero addresses", async function () {
      const BTCStakingVault = await ethers.getContractFactory("BTCStakingVault");
      await expect(
        upgrades.deployProxy(
          BTCStakingVault,
          [
            ethers.constants.AddressZero,
            stBTC.address,
            treasury.address,
            insuranceFund.address
          ],
          { initializer: "initialize" }
        )
      ).to.be.revertedWith("ZeroAddress");
    });
  });

  describe("Staking", function () {
    it("Should allow users to stake BTC", async function () {
      await expect(vault.connect(user1).stake(STAKE_AMOUNT))
        .to.emit(vault, "Staked")
        .withArgs(user1.address, STAKE_AMOUNT, ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12));

      const userInfo = await vault.getUserInfo(user1.address);
      expect(userInfo.stakedAmount).to.equal(STAKE_AMOUNT);
      expect(userInfo.shares).to.equal(ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12));

      expect(await vault.totalStaked()).to.equal(STAKE_AMOUNT);
      expect(await stBTC.balanceOf(user1.address)).to.equal(STAKE_AMOUNT);
    });

    it("Should calculate shares correctly for multiple stakes", async function () {
      // First stake
      await vault.connect(user1).stake(STAKE_AMOUNT);
      
      // Simulate yield by sending tokens to vault
      const yield = ethers.utils.parseUnits("1", 8); // 1 BTC yield
      await btcToken.mint(vault.address, yield);
      await vault.setTotalStaked(STAKE_AMOUNT.add(yield));

      // Second stake should get proportional shares
      await vault.connect(user2).stake(STAKE_AMOUNT);
      
      const user1Info = await vault.getUserInfo(user1.address);
      const user2Info = await vault.getUserInfo(user2.address);
      
      // User2 should get fewer shares due to yield
      expect(user2Info.shares).to.be.lt(user1Info.shares);
    });

    it("Should enforce minimum stake amount", async function () {
      const tooSmall = MIN_STAKE.sub(1);
      await expect(vault.connect(user1).stake(tooSmall))
        .to.be.revertedWith("AmountTooLow");
    });

    it("Should enforce maximum stake amount", async function () {
      const tooLarge = MAX_STAKE.add(1);
      await btcToken.mint(user1.address, tooLarge);
      await expect(vault.connect(user1).stake(tooLarge))
        .to.be.revertedWith("AmountTooHigh");
    });

    it("Should not allow staking when paused", async function () {
      await vault.connect(guardian).pause();
      await expect(vault.connect(user1).stake(STAKE_AMOUNT))
        .to.be.revertedWith("Pausable: paused");
    });
  });

  describe("Unstaking", function () {
    beforeEach(async function () {
      await vault.connect(user1).stake(STAKE_AMOUNT);
    });

    it("Should allow requesting unstake", async function () {
      const shares = (await vault.getUserInfo(user1.address)).shares;
      
      await expect(vault.connect(user1).requestUnstake(shares))
        .to.emit(vault, "UnstakeRequested");

      const userInfo = await vault.getUserInfo(user1.address);
      expect(userInfo.unstakeRequestAmount).to.equal(shares);
      expect(userInfo.unstakeRequestBlock).to.be.gt(0);
    });

    it("Should enforce unstake delay", async function () {
      const shares = (await vault.getUserInfo(user1.address)).shares;
      await vault.connect(user1).requestUnstake(shares);

      await expect(vault.connect(user1).executeUnstake())
        .to.be.revertedWith("UnstakeDelayNotMet");
    });

    it("Should allow executing unstake after delay", async function () {
      const shares = (await vault.getUserInfo(user1.address)).shares;
      await vault.connect(user1).requestUnstake(shares);

      // Mine blocks to pass delay
      await network.provider.send("hardhat_mine", ["0xc480"]); // Mine 50400 blocks

      await expect(vault.connect(user1).executeUnstake())
        .to.emit(vault, "Unstaked")
        .withArgs(user1.address, STAKE_AMOUNT, shares);

      expect(await btcToken.balanceOf(user1.address)).to.equal(INITIAL_BALANCE);
      expect(await stBTC.balanceOf(user1.address)).to.equal(0);
    });

    it("Should allow instant unstake with penalty", async function () {
      const shares = (await vault.getUserInfo(user1.address)).shares;
      const expectedPenalty = STAKE_AMOUNT.mul(500).div(10000); // 5% penalty
      const expectedReturn = STAKE_AMOUNT.sub(expectedPenalty);

      await expect(vault.connect(user1).unstake(shares))
        .to.emit(vault, "Unstaked")
        .withArgs(user1.address, expectedReturn, shares);

      expect(await btcToken.balanceOf(user1.address)).to.equal(
        INITIAL_BALANCE.sub(STAKE_AMOUNT).add(expectedReturn)
      );
      expect(await btcToken.balanceOf(insuranceFund.address)).to.equal(expectedPenalty);
    });
  });

  describe("Strategy Management", function () {
    it("Should allow adding strategies", async function () {
      await expect(vault.addStrategy(strategy.address, 5000)) // 50% allocation
        .to.emit(vault, "StrategyAdded")
        .withArgs(strategy.address, 5000);

      const strategies = await vault.getActiveStrategies();
      expect(strategies).to.include(strategy.address);
    });

    it("Should enforce strategy limits", async function () {
      // Add maximum strategies
      for (let i = 0; i < 20; i++) {
        const Strategy = await ethers.getContractFactory("LendingStrategy");
        const newStrategy = await Strategy.deploy(
          vault.address,
          btcToken.address,
          ethers.constants.AddressZero,
          ethers.constants.AddressZero,
          ethers.constants.AddressZero,
          ethers.constants.AddressZero
        );
        await vault.addStrategy(newStrategy.address, 500); // 5% each
      }

      // Try to add one more
      const Strategy = await ethers.getContractFactory("LendingStrategy");
      const extraStrategy = await Strategy.deploy(
        vault.address,
        btcToken.address,
        ethers.constants.AddressZero,
        ethers.constants.AddressZero,
        ethers.constants.AddressZero,
        ethers.constants.AddressZero
      );
      
      await expect(vault.addStrategy(extraStrategy.address, 500))
        .to.be.revertedWith("TooManyStrategies");
    });

    it("Should distribute funds to strategies on stake", async function () {
      await vault.addStrategy(strategy.address, 10000); // 100% allocation
      
      // Mock the strategy deposit function
      await btcToken.mint(strategy.address, STAKE_AMOUNT);
      
      await vault.connect(user1).stake(STAKE_AMOUNT);
      
      const strategyInfo = await vault.getStrategyInfo(strategy.address);
      expect(strategyInfo.totalDeposited).to.equal(STAKE_AMOUNT);
    });
  });

  describe("Yield Generation and Harvesting", function () {
    beforeEach(async function () {
      await vault.addStrategy(strategy.address, 10000);
      await vault.connect(user1).stake(STAKE_AMOUNT);
      await vault.connect(user2).stake(STAKE_AMOUNT);
    });

    it("Should distribute rewards correctly", async function () {
      // Simulate yield
      const yieldAmount = ethers.utils.parseUnits("2", 8); // 2 BTC yield
      await btcToken.mint(vault.address, yieldAmount);

      // Calculate expected fees
      const protocolFee = yieldAmount.mul(200).div(10000); // 2%
      const performanceFee = yieldAmount.mul(2000).div(10000); // 20%
      const insuranceFee = yieldAmount.mul(50).div(10000); // 0.5%
      const netYield = yieldAmount.sub(protocolFee).sub(performanceFee).sub(insuranceFee);

      await expect(vault.connect(strategist).harvest())
        .to.emit(vault, "RewardsDistributed");

      // Check fee distribution
      expect(await btcToken.balanceOf(treasury.address)).to.be.gte(protocolFee.add(performanceFee));
      expect(await btcToken.balanceOf(insuranceFund.address)).to.be.gte(insuranceFee);

      // Check user rewards
      const user1Rewards = await vault.pendingRewards(user1.address);
      const user2Rewards = await vault.pendingRewards(user2.address);
      
      // Rewards should be split equally since stakes are equal
      expect(user1Rewards).to.be.closeTo(netYield.div(2), ethers.utils.parseUnits("0.001", 8));
      expect(user2Rewards).to.be.closeTo(netYield.div(2), ethers.utils.parseUnits("0.001", 8));
    });

    it("Should update stBTC price on rebase", async function () {
      const yieldAmount = ethers.utils.parseUnits("2", 8);
      await btcToken.mint(vault.address, yieldAmount);

      const totalBefore = await vault.totalStaked();
      await vault.connect(strategist).harvest();
      
      // stBTC total supply should increase
      const totalAfter = await vault.totalStaked();
      expect(totalAfter).to.be.gt(totalBefore);
      
      // But user shares should remain the same
      const user1Info = await vault.getUserInfo(user1.address);
      expect(user1Info.shares).to.equal(ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12));
    });
  });

  describe("Compound", function () {
    beforeEach(async function () {
      await vault.connect(user1).stake(STAKE_AMOUNT);
      
      // Generate some rewards
      const yieldAmount = ethers.utils.parseUnits("1", 8);
      await btcToken.mint(vault.address, yieldAmount);
      await vault.setAccRewardPerShare(ethers.utils.parseEther("0.1"));
    });

    it("Should allow users to compound rewards", async function () {
      const pendingBefore = await vault.pendingRewards(user1.address);
      expect(pendingBefore).to.be.gt(0);

      await expect(vault.connect(user1).compound())
        .to.emit(vault, "Compounded");

      const userInfo = await vault.getUserInfo(user1.address);
      expect(userInfo.pendingRewards).to.equal(0);
      expect(userInfo.stakedAmount).to.be.gt(STAKE_AMOUNT);
    });
  });

  describe("Emergency Functions", function () {
    beforeEach(async function () {
      await vault.connect(user1).stake(STAKE_AMOUNT);
    });

    it("Should allow emergency withdraw when enabled", async function () {
      await vault.setEmergencyWithdrawEnabled(user1.address, true);
      
      await expect(vault.connect(user1).emergencyWithdraw())
        .to.emit(vault, "EmergencyWithdraw")
        .withArgs(user1.address, STAKE_AMOUNT);

      expect(await btcToken.balanceOf(user1.address)).to.equal(INITIAL_BALANCE);
      expect(await stBTC.balanceOf(user1.address)).to.equal(0);
    });

    it("Should not allow emergency withdraw when not enabled", async function () {
      await expect(vault.connect(user1).emergencyWithdraw())
        .to.be.revertedWith("EmergencyWithdrawNotEnabled");
    });

    it("Should allow guardian to pause", async function () {
      await expect(vault.connect(guardian).pause())
        .to.emit(vault, "Paused");

      expect(await vault.paused()).to.be.true;
    });

    it("Should only allow admin to unpause", async function () {
      await vault.connect(guardian).pause();
      
      await expect(vault.connect(guardian).unpause())
        .to.be.reverted;

      await expect(vault.connect(owner).unpause())
        .to.emit(vault, "Unpaused");
    });
  });

  describe("Access Control", function () {
    it("Should enforce role requirements", async function () {
      await expect(vault.connect(user1).addStrategy(strategy.address, 5000))
        .to.be.reverted;

      await expect(vault.connect(user1).harvest())
        .to.be.reverted;

      await expect(vault.connect(user1).pause())
        .to.be.reverted;

      await expect(vault.connect(user1).setProtocolFee(300))
        .to.be.reverted;
    });

    it("Should allow role management", async function () {
      const ADMIN_ROLE = await vault.ADMIN_ROLE();
      
      await vault.grantRole(ADMIN_ROLE, user1.address);
      expect(await vault.hasRole(ADMIN_ROLE, user1.address)).to.be.true;

      await vault.revokeRole(ADMIN_ROLE, user1.address);
      expect(await vault.hasRole(ADMIN_ROLE, user1.address)).to.be.false;
    });
  });

  describe("Fee Management", function () {
    it("Should allow updating protocol fee", async function () {
      await expect(vault.setProtocolFee(300))
        .to.emit(vault, "FeeUpdated")
        .withArgs(300);

      expect(await vault.protocolFeeBps()).to.equal(300);
    });

    it("Should enforce fee limits", async function () {
      await expect(vault.setProtocolFee(10001))
        .to.be.revertedWith("InvalidFee");
    });
  });

  describe("View Functions", function () {
    beforeEach(async function () {
      await vault.connect(user1).stake(STAKE_AMOUNT);
    });

    it("Should correctly convert shares to amount", async function () {
      const shares = ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12);
      const amount = await vault.shareToAmount(shares);
      expect(amount).to.equal(STAKE_AMOUNT);
    });

    it("Should correctly convert amount to shares", async function () {
      const shares = await vault.amountToShare(STAKE_AMOUNT);
      expect(shares).to.equal(ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12));
    });

    it("Should return correct user info", async function () {
      const info = await vault.getUserInfo(user1.address);
      expect(info.stakedAmount).to.equal(STAKE_AMOUNT);
      expect(info.shares).to.equal(ethers.BigNumber.from(STAKE_AMOUNT).mul(1e12));
      expect(info.lastStakeBlock).to.be.gt(0);
    });
  });
});