// scripts/deploy.ts
import { ethers, upgrades, network } from "hardhat";
import { Contract } from "ethers";
import * as fs from "fs";
import * as path from "path";

interface DeploymentAddresses {
  network: string;
  deployer: string;
  timestamp: number;
  contracts: {
    BTCToken?: string;
    BTCStakingVault: string;
    BTCStakingVaultImplementation: string;
    LiquidStakingToken: string;
    LiquidStakingTokenImplementation: string;
    BTCYToken: string;
    Treasury: string;
    InsuranceFund: string;
    LendingStrategy: string;
    Timelock: string;
    Governor: string;
  };
  parameters: {
    protocolFeeBps: number;
    performanceFeeBps: number;
    insuranceFeeBps: number;
    minStakeAmount: string;
    maxStakeAmount: string;
    unstakeDelayBlocks: number;
    timelockDelay: number;
  };
}

async function main() {
  console.log("🚀 Starting BTCYield deployment...");
  console.log(`📍 Network: ${network.name}`);

  // Get signers
  const [deployer, treasury, insuranceFund, guardian] = await ethers.getSigners();
  console.log(`👤 Deployer: ${deployer.address}`);
  console.log(`💰 Treasury: ${treasury.address}`);
  console.log(`🛡️ Insurance Fund: ${insuranceFund.address}`);
  console.log(`👮 Guardian: ${guardian.address}`);

  // Check deployer balance
  const deployerBalance = await deployer.getBalance();
  console.log(`💸 Deployer balance: ${ethers.utils.formatEther(deployerBalance)} ETH`);

  // Deploy parameters
  const PROTOCOL_FEE_BPS = 200; // 2%
  const PERFORMANCE_FEE_BPS = 2000; // 20%
  const INSURANCE_FEE_BPS = 50; // 0.5%
  const MIN_STAKE_AMOUNT = ethers.utils.parseUnits("0.01", 8); // 0.01 BTC
  const MAX_STAKE_AMOUNT = ethers.utils.parseUnits("1000", 8); // 1000 BTC
  const UNSTAKE_DELAY_BLOCKS = 50400; // ~7 days
  const TIMELOCK_DELAY = 172800; // 2 days in seconds

  let btcTokenAddress: string;

  // Deploy Mock BTC Token for testnet
  if (network.name !== "mainnet") {
    console.log("\n📦 Deploying Mock BTC Token...");
    const MockBTC = await ethers.getContractFactory("MockBTC");
    const mockBTC = await MockBTC.deploy("Mock Bitcoin", "mBTC");
    await mockBTC.deployed();
    btcTokenAddress = mockBTC.address;
    console.log(`✅ Mock BTC deployed at: ${mockBTC.address}`);

    // Mint some tokens for testing
    const mintAmount = ethers.utils.parseUnits("1000", 8);
    await mockBTC.mint(deployer.address, mintAmount);
    console.log(`✅ Minted ${ethers.utils.formatUnits(mintAmount, 8)} mBTC to deployer`);
  } else {
    // Use actual BTC token address on mainnet
    btcTokenAddress = process.env.BTC_TOKEN_ADDRESS || "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599"; // WBTC
  }

  // Deploy BTCY Governance Token
  console.log("\n📦 Deploying BTCY Governance Token...");
  const BTCYToken = await ethers.getContractFactory("BTCYToken");
  const btcyToken = await BTCYToken.deploy(treasury.address);
  await btcyToken.deployed();
  console.log(`✅ BTCY Token deployed at: ${btcyToken.address}`);

  // Deploy Liquid Staking Token (stBTC) - Upgradeable
  console.log("\n📦 Deploying Liquid Staking Token (stBTC)...");
  const LiquidStakingToken = await ethers.getContractFactory("LiquidStakingToken");
  const liquidStakingToken = await upgrades.deployProxy(
    LiquidStakingToken,
    ["Staked BTC", "stBTC", deployer.address], // Temporary vault address
    { initializer: "initialize", kind: "uups" }
  );
  await liquidStakingToken.deployed();
  console.log(`✅ stBTC Token deployed at: ${liquidStakingToken.address}`);

  // Deploy BTC Staking Vault - Upgradeable
  console.log("\n📦 Deploying BTC Staking Vault...");
  const BTCStakingVault = await ethers.getContractFactory("BTCStakingVault");
  const stakingVault = await upgrades.deployProxy(
    BTCStakingVault,
    [
      btcTokenAddress,
      liquidStakingToken.address,
      treasury.address,
      insuranceFund.address
    ],
    { initializer: "initialize", kind: "uups" }
  );
  await stakingVault.deployed();
  console.log(`✅ BTC Staking Vault deployed at: ${stakingVault.address}`);

  // Update stBTC vault address
  console.log("\n🔧 Updating stBTC vault address...");
  await liquidStakingToken.setStakingVault(stakingVault.address);
  console.log("✅ stBTC vault address updated");

  // Deploy Timelock
  console.log("\n📦 Deploying Timelock...");
  const Timelock = await ethers.getContractFactory("TimelockController");
  const timelock = await Timelock.deploy(
    TIMELOCK_DELAY,
    [deployer.address], // proposers
    [deployer.address], // executors
    deployer.address // admin
  );
  await timelock.deployed();
  console.log(`✅ Timelock deployed at: ${timelock.address}`);

  // Deploy Governor
  console.log("\n📦 Deploying Governor...");
  const Governor = await ethers.getContractFactory("BTCYieldGovernor");
  const governor = await Governor.deploy(
    btcyToken.address,
    timelock.address,
    4, // voting delay (blocks)
    50400, // voting period (blocks) ~7 days
    ethers.utils.parseEther("100000") // proposal threshold 100k BTCY
  );
  await governor.deployed();
  console.log(`✅ Governor deployed at: ${governor.address}`);

  // Deploy Lending Strategy
  console.log("\n📦 Deploying Lending Strategy...");
  const LendingStrategy = await ethers.getContractFactory("LendingStrategy");
  const lendingStrategy = await LendingStrategy.deploy(
    stakingVault.address,
    btcTokenAddress,
    ethers.constants.AddressZero, // Lending pool (would be Aave/Compound)
    ethers.constants.AddressZero, // aToken
    ethers.constants.AddressZero, // Reward token
    ethers.constants.AddressZero  // Router
  );
  await lendingStrategy.deployed();
  console.log(`✅ Lending Strategy deployed at: ${lendingStrategy.address}`);

  // Configure contracts
  console.log("\n🔧 Configuring contracts...");

  // Set up roles
  console.log("Setting up roles...");
  const ADMIN_ROLE = await stakingVault.ADMIN_ROLE();
  const STRATEGIST_ROLE = await stakingVault.STRATEGIST_ROLE();
  const GUARDIAN_ROLE = await stakingVault.GUARDIAN_ROLE();

  await stakingVault.grantRole(ADMIN_ROLE, timelock.address);
  await stakingVault.grantRole(STRATEGIST_ROLE, deployer.address);
  await stakingVault.grantRole(GUARDIAN_ROLE, guardian.address);
  console.log("✅ Roles configured");

  // Add lending strategy to vault
  console.log("Adding lending strategy...");
  await stakingVault.addStrategy(lendingStrategy.address, 10000); // 100% allocation
  console.log("✅ Lending strategy added");

  // Configure Timelock roles
  console.log("Configuring timelock...");
  const PROPOSER_ROLE = await timelock.PROPOSER_ROLE();
  const EXECUTOR_ROLE = await timelock.EXECUTOR_ROLE();
  const TIMELOCK_ADMIN_ROLE = await timelock.TIMELOCK_ADMIN_ROLE();

  await timelock.grantRole(PROPOSER_ROLE, governor.address);
  await timelock.grantRole(EXECUTOR_ROLE, ethers.constants.AddressZero); // Anyone can execute
  await timelock.revokeRole(TIMELOCK_ADMIN_ROLE, deployer.address); // Renounce admin
  console.log("✅ Timelock configured");

  // Get implementation addresses
  const vaultImplementation = await upgrades.erc1967.getImplementationAddress(stakingVault.address);
  const stBTCImplementation = await upgrades.erc1967.getImplementationAddress(liquidStakingToken.address);

  // Prepare deployment data
  const deploymentData: DeploymentAddresses = {
    network: network.name,
    deployer: deployer.address,
    timestamp: Date.now(),
    contracts: {
      BTCToken: btcTokenAddress,
      BTCStakingVault: stakingVault.address,
      BTCStakingVaultImplementation: vaultImplementation,
      LiquidStakingToken: liquidStakingToken.address,
      LiquidStakingTokenImplementation: stBTCImplementation,
      BTCYToken: btcyToken.address,
      Treasury: treasury.address,
      InsuranceFund: insuranceFund.address,
      LendingStrategy: lendingStrategy.address,
      Timelock: timelock.address,
      Governor: governor.address,
    },
    parameters: {
      protocolFeeBps: PROTOCOL_FEE_BPS,
      performanceFeeBps: PERFORMANCE_FEE_BPS,
      insuranceFeeBps: INSURANCE_FEE_BPS,
      minStakeAmount: MIN_STAKE_AMOUNT.toString(),
      maxStakeAmount: MAX_STAKE_AMOUNT.toString(),
      unstakeDelayBlocks: UNSTAKE_DELAY_BLOCKS,
      timelockDelay: TIMELOCK_DELAY,
    },
  };

  // Save deployment addresses
  const deploymentsDir = path.join(__dirname, "../deployments");
  if (!fs.existsSync(deploymentsDir)) {
    fs.mkdirSync(deploymentsDir, { recursive: true });
  }

  const filename = `${network.name}-${Date.now()}.json`;
  const filepath = path.join(deploymentsDir, filename);
  fs.writeFileSync(filepath, JSON.stringify(deploymentData, null, 2));

  // Also save as latest
  const latestPath = path.join(deploymentsDir, `${network.name}-latest.json`);
  fs.writeFileSync(latestPath, JSON.stringify(deploymentData, null, 2));

  console.log(`\n✅ Deployment data saved to: ${filepath}`);
  console.log(`✅ Latest deployment: ${latestPath}`);

  // Print summary
  console.log("\n📊 Deployment Summary:");
  console.log("====================");
  console.log(`Network: ${network.name}`);
  console.log(`BTC Token: ${btcTokenAddress}`);
  console.log(`BTCY Token: ${btcyToken.address}`);
  console.log(`stBTC Token: ${liquidStakingToken.address}`);
  console.log(`Staking Vault: ${stakingVault.address}`);
  console.log(`Lending Strategy: ${lendingStrategy.address}`);
  console.log(`Timelock: ${timelock.address}`);
  console.log(`Governor: ${governor.address}`);
  console.log("====================");

  // Verify contracts on Etherscan (if not local)
  if (network.name !== "hardhat" && network.name !== "localhost") {
    console.log("\n📝 Preparing contract verification...");
    console.log("Run the following commands to verify contracts:");
    console.log(`npx hardhat verify --network ${network.name} ${btcyToken.address} ${treasury.address}`);
    console.log(`npx hardhat verify --network ${network.name} ${lendingStrategy.address} ${stakingVault.address} ${btcTokenAddress} ${ethers.constants.AddressZero} ${ethers.constants.AddressZero} ${ethers.constants.AddressZero} ${ethers.constants.AddressZero}`);
  }

  console.log("\n✅ Deployment completed successfully!");
}

// Handle errors
main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("❌ Deployment failed:", error);
    process.exit(1);
  });