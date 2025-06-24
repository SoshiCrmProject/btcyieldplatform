// scripts/deployMultiChain.ts
import { ethers, upgrades, network } from "hardhat";
import { Contract } from "ethers";
import * as fs from "fs";
import * as path from "path";
import dotenv from "dotenv";

dotenv.config();

interface ChainConfig {
  name: string;
  chainId: number;
  rpcUrl: string;
  explorerUrl: string;
  explorerApiKey: string;
  btcTokenAddress?: string;
  chainlinkBtcUsd?: string;
  chainlinkEthUsd?: string;
  uniswapV3Factory?: string;
  uniswapV3Router?: string;
  confirmations: number;
}

interface DeploymentResult {
  chain: string;
  chainId: number;
  timestamp: number;
  deployer: string;
  contracts: {
    [key: string]: {
      address: string;
      implementation?: string;
      deploymentHash: string;
      verified: boolean;
    };
  };
  gasUsed: string;
  deploymentCost: string;
}

const CHAIN_CONFIGS: { [key: string]: ChainConfig } = {
  ethereum: {
    name: "Ethereum Mainnet",
    chainId: 1,
    rpcUrl: process.env.ETHEREUM_RPC_URL || "",
    explorerUrl: "https://api.etherscan.io/api",
    explorerApiKey: process.env.ETHERSCAN_API_KEY || "",
    btcTokenAddress: "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599", // WBTC
    chainlinkBtcUsd: "0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c",
    chainlinkEthUsd: "0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419",
    uniswapV3Factory: "0x1F98431c8aD98523631AE4a59f267346ea31F984",
    uniswapV3Router: "0xE592427A0AEce92De3Edee1F18E0157C05861564",
    confirmations: 2
  },
  arbitrum: {
    name: "Arbitrum One",
    chainId: 42161,
    rpcUrl: process.env.ARBITRUM_RPC_URL || "",
    explorerUrl: "https://api.arbiscan.io/api",
    explorerApiKey: process.env.ARBISCAN_API_KEY || "",
    btcTokenAddress: "0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f", // WBTC
    chainlinkBtcUsd: "0x6ce185860a4963106506C203335A2910413708e9",
    chainlinkEthUsd: "0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612",
    uniswapV3Factory: "0x1F98431c8aD98523631AE4a59f267346ea31F984",
    uniswapV3Router: "0xE592427A0AEce92De3Edee1F18E0157C05861564",
    confirmations: 2
  },
  optimism: {
    name: "Optimism",
    chainId: 10,
    rpcUrl: process.env.OPTIMISM_RPC_URL || "",
    explorerUrl: "https://api-optimistic.etherscan.io/api",
    explorerApiKey: process.env.OPTIMISTIC_ETHERSCAN_API_KEY || "",
    btcTokenAddress: "0x68f180fcCe6836688e9084f035309E29Bf0A2095", // WBTC
    chainlinkBtcUsd: "0xD702DD976Fb76Fffc2D3963D037dfDae5b04E593",
    chainlinkEthUsd: "0x13e3Ee699D1909E989722E753853AE30b17e08c5",
    uniswapV3Factory: "0x1F98431c8aD98523631AE4a59f267346ea31F984",
    uniswapV3Router: "0xE592427A0AEce92De3Edee1F18E0157C05861564",
    confirmations: 2
  },
  polygon: {
    name: "Polygon",
    chainId: 137,
    rpcUrl: process.env.POLYGON_RPC_URL || "",
    explorerUrl: "https://api.polygonscan.com/api",
    explorerApiKey: process.env.POLYGONSCAN_API_KEY || "",
    btcTokenAddress: "0x1bfd67037b42cf73acF2047067bd4F2C47D9BfD6", // WBTC
    chainlinkBtcUsd: "0xc907E116054Ad103354f2D350FD2514433D57F6f",
    chainlinkEthUsd: "0xF9680D99D6C9589e2a93a78A04A279e509205945",
    uniswapV3Factory: "0x1F98431c8aD98523631AE4a59f267346ea31F984",
    uniswapV3Router: "0xE592427A0AEce92De3Edee1F18E0157C05861564",
    confirmations: 5
  },
  base: {
    name: "Base",
    chainId: 8453,
    rpcUrl: process.env.BASE_RPC_URL || "",
    explorerUrl: "https://api.basescan.org/api",
    explorerApiKey: process.env.BASESCAN_API_KEY || "",
    btcTokenAddress: "", // To be determined
    chainlinkBtcUsd: "",
    chainlinkEthUsd: "0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70",
    uniswapV3Factory: "0x33128a8fC17869897dcE68Ed026d694621f6FDfD",
    uniswapV3Router: "0x2626664c2603336E57B271c5C0b26F421741e481",
    confirmations: 2
  }
};

class MultiChainDeployer {
  private results: DeploymentResult[] = [];
  private gasTracker = {
    total: ethers.BigNumber.from(0),
    byChain: {} as { [chain: string]: ethers.BigNumber }
  };

  async deployToChain(chainName: string): Promise<DeploymentResult> {
    const config = CHAIN_CONFIGS[chainName];
    if (!config) {
      throw new Error(`Chain configuration not found for ${chainName}`);
    }

    console.log(`\n🚀 Deploying to ${config.name} (Chain ID: ${config.chainId})`);
    
    // Setup provider
    const provider = new ethers.providers.JsonRpcProvider(config.rpcUrl);
    const deployer = new ethers.Wallet(process.env.DEPLOYER_PRIVATE_KEY!, provider);
    
    console.log(`📍 Deployer: ${deployer.address}`);
    
    const balance = await deployer.getBalance();
    console.log(`💰 Balance: ${ethers.utils.formatEther(balance)} ETH`);

    const result: DeploymentResult = {
      chain: chainName,
      chainId: config.chainId,
      timestamp: Date.now(),
      deployer: deployer.address,
      contracts: {},
      gasUsed: "0",
      deploymentCost: "0"
    };

    try {
      // Track gas usage
      let totalGasUsed = ethers.BigNumber.from(0);
      const startBalance = await deployer.getBalance();

      // Deploy contracts in order
      console.log("\n📦 Deploying contracts...");

      // 1. Deploy MockBTC (testnet only)
      let btcTokenAddress = config.btcTokenAddress;
      if (!btcTokenAddress && chainName !== "ethereum") {
        console.log("Deploying Mock BTC...");
        const MockBTC = await ethers.getContractFactory("MockBTC", deployer);
        const mockBTC = await MockBTC.deploy("Mock Bitcoin", "mBTC");
        await mockBTC.deployTransaction.wait(config.confirmations);
        
        btcTokenAddress = mockBTC.address;
        result.contracts.MockBTC = {
          address: mockBTC.address,
          deploymentHash: mockBTC.deployTransaction.hash,
          verified: false
        };
        
        totalGasUsed = totalGasUsed.add(mockBTC.deployTransaction.gasLimit!);
      }

      // 2. Deploy BTCY Token
      console.log("Deploying BTCY Token...");
      const BTCYToken = await ethers.getContractFactory("BTCYToken", deployer);
      const btcyToken = await BTCYToken.deploy(deployer.address);
      await btcyToken.deployTransaction.wait(config.confirmations);
      
      result.contracts.BTCYToken = {
        address: btcyToken.address,
        deploymentHash: btcyToken.deployTransaction.hash,
        verified: false
      };
      
      totalGasUsed = totalGasUsed.add(btcyToken.deployTransaction.gasLimit!);

      // 3. Deploy Liquid Staking Token (Upgradeable)
      console.log("Deploying Liquid Staking Token...");
      const LiquidStakingToken = await ethers.getContractFactory("LiquidStakingToken", deployer);
      const stBTC = await upgrades.deployProxy(
        LiquidStakingToken,
        ["Staked BTC", "stBTC", deployer.address],
        { initializer: "initialize", kind: "uups" }
      );
      await stBTC.deployed();
      
      const stBTCImpl = await upgrades.erc1967.getImplementationAddress(stBTC.address);
      result.contracts.LiquidStakingToken = {
        address: stBTC.address,
        implementation: stBTCImpl,
        deploymentHash: stBTC.deployTransaction.hash,
        verified: false
      };

      // 4. Deploy Treasury
      console.log("Deploying Treasury...");
      const Treasury = await ethers.getContractFactory("Treasury", deployer);
      const treasury = await Treasury.deploy(deployer.address, 2, ethers.utils.parseUnits("100", 8));
      await treasury.deployTransaction.wait(config.confirmations);
      
      result.contracts.Treasury = {
        address: treasury.address,
        deploymentHash: treasury.deployTransaction.hash,
        verified: false
      };

      // 5. Deploy Insurance Fund
      console.log("Deploying Insurance Fund...");
      const InsuranceFund = await ethers.getContractFactory("InsuranceFund", deployer);
      const insuranceFund = await InsuranceFund.deploy(btcTokenAddress!, deployer.address);
      await insuranceFund.deployTransaction.wait(config.confirmations);
      
      result.contracts.InsuranceFund = {
        address: insuranceFund.address,
        deploymentHash: insuranceFund.deployTransaction.hash,
        verified: false
      };

      // 6. Deploy Staking Vault (Upgradeable)
      console.log("Deploying Staking Vault...");
      const BTCStakingVault = await ethers.getContractFactory("BTCStakingVault", deployer);
      const vault = await upgrades.deployProxy(
        BTCStakingVault,
        [btcTokenAddress!, stBTC.address, treasury.address, insuranceFund.address],
        { initializer: "initialize", kind: "uups" }
      );
      await vault.deployed();
      
      const vaultImpl = await upgrades.erc1967.getImplementationAddress(vault.address);
      result.contracts.BTCStakingVault = {
        address: vault.address,
        implementation: vaultImpl,
        deploymentHash: vault.deployTransaction.hash,
        verified: false
      };

      // 7. Update stBTC vault address
      console.log("Updating stBTC vault address...");
      const updateTx = await stBTC.setStakingVault(vault.address);
      await updateTx.wait(config.confirmations);

      // 8. Deploy Price Oracle
      console.log("Deploying Price Oracle...");
      const PriceOracle = await ethers.getContractFactory("PriceOracle", deployer);
      const priceOracle = await PriceOracle.deploy();
      await priceOracle.deployTransaction.wait(config.confirmations);
      
      result.contracts.PriceOracle = {
        address: priceOracle.address,
        deploymentHash: priceOracle.deployTransaction.hash,
        verified: false
      };

      // 9. Configure Price Oracle
      if (config.chainlinkBtcUsd) {
        console.log("Configuring price feeds...");
        await priceOracle.registerPair(btcTokenAddress!, deployer.address);
        await priceOracle.addOracle(
          btcTokenAddress!,
          deployer.address,
          config.chainlinkBtcUsd,
          0, // Chainlink
          10000, // 100% weight
          3600, // 1 hour heartbeat
          8, // decimals
          "Chainlink BTC/USD"
        );
      }

      // 10. Deploy Strategies
      console.log("Deploying Lending Strategy...");
      const LendingStrategy = await ethers.getContractFactory("LendingStrategy", deployer);
      const lendingStrategy = await LendingStrategy.deploy(
        vault.address,
        btcTokenAddress!,
        ethers.constants.AddressZero, // Placeholder for lending pool
        ethers.constants.AddressZero,
        ethers.constants.AddressZero,
        ethers.constants.AddressZero
      );
      await lendingStrategy.deployTransaction.wait(config.confirmations);
      
      result.contracts.LendingStrategy = {
        address: lendingStrategy.address,
        deploymentHash: lendingStrategy.deployTransaction.hash,
        verified: false
      };

      // 11. Deploy Bridge
      console.log("Deploying Bridge...");
      const BTCYieldBridge = await ethers.getContractFactory("BTCYieldBridge", deployer);
      const bridge = await BTCYieldBridge.deploy(
        stBTC.address,
        treasury.address,
        3, // Required validations
        ethers.utils.parseUnits("1000", 8) // Daily limit
      );
      await bridge.deployTransaction.wait(config.confirmations);
      
      result.contracts.BTCYieldBridge = {
        address: bridge.address,
        deploymentHash: bridge.deployTransaction.hash,
        verified: false
      };

      // 12. Setup roles and permissions
      console.log("Setting up roles and permissions...");
      
      // Grant minter role to bridge
      const MINTER_ROLE = await stBTC.MINTER_ROLE();
      await stBTC.grantRole(MINTER_ROLE, bridge.address);
      
      // Add lending strategy to vault
      await vault.addStrategy(lendingStrategy.address, 10000); // 100% allocation

      // Calculate deployment cost
      const endBalance = await deployer.getBalance();
      const deploymentCost = startBalance.sub(endBalance);
      
      result.gasUsed = totalGasUsed.toString();
      result.deploymentCost = ethers.utils.formatEther(deploymentCost);
      
      console.log(`\n✅ Deployment to ${config.name} completed!`);
      console.log(`⛽ Total gas used: ${totalGasUsed.toString()}`);
      console.log(`💸 Deployment cost: ${result.deploymentCost} ETH`);

      // Save deployment data
      await this.saveDeploymentData(result);
      
      return result;

    } catch (error) {
      console.error(`❌ Deployment to ${config.name} failed:`, error);
      throw error;
    }
  }

  async deployToAllChains(chains: string[]): Promise<void> {
    console.log("🌐 Starting multi-chain deployment...");
    console.log(`📍 Target chains: ${chains.join(", ")}`);

    for (const chain of chains) {
      try {
        const result = await this.deployToChain(chain);
        this.results.push(result);
        this.gasTracker.byChain[chain] = ethers.BigNumber.from(result.gasUsed);
        this.gasTracker.total = this.gasTracker.total.add(result.gasUsed);
      } catch (error) {
        console.error(`Failed to deploy to ${chain}:`, error);
      }
    }

    await this.generateDeploymentReport();
  }

  private async saveDeploymentData(result: DeploymentResult): Promise<void> {
    const deploymentsDir = path.join(__dirname, "../deployments");
    if (!fs.existsSync(deploymentsDir)) {
      fs.mkdirSync(deploymentsDir, { recursive: true });
    }

    const filename = `${result.chain}-${result.chainId}-${Date.now()}.json`;
    const filepath = path.join(deploymentsDir, filename);
    
    fs.writeFileSync(filepath, JSON.stringify(result, null, 2));
    
    // Also save as latest
    const latestPath = path.join(deploymentsDir, `${result.chain}-latest.json`);
    fs.writeFileSync(latestPath, JSON.stringify(result, null, 2));
    
    console.log(`📄 Deployment data saved to: ${filename}`);
  }

  private async generateDeploymentReport(): Promise<void> {
    const reportPath = path.join(__dirname, "../deployments/deployment-report.md");
    
    let report = `# BTCYield Multi-Chain Deployment Report\n\n`;
    report += `Generated: ${new Date().toISOString()}\n\n`;
    
    report += `## Summary\n\n`;
    report += `- Total chains deployed: ${this.results.length}\n`;
    report += `- Total gas used: ${this.gasTracker.total.toString()}\n\n`;
    
    report += `## Deployments\n\n`;
    
    for (const result of this.results) {
      const config = CHAIN_CONFIGS[result.chain];
      report += `### ${config.name} (Chain ID: ${result.chainId})\n\n`;
      report += `- Deployer: ${result.deployer}\n`;
      report += `- Timestamp: ${new Date(result.timestamp).toISOString()}\n`;
      report += `- Gas Used: ${result.gasUsed}\n`;
      report += `- Cost: ${result.deploymentCost} ETH\n\n`;
      
      report += `#### Contracts\n\n`;
      report += `| Contract | Address | Implementation | Verified |\n`;
      report += `|----------|---------|----------------|----------|\n`;
      
      for (const [name, contract] of Object.entries(result.contracts)) {
        const impl = contract.implementation || "N/A";
        const verified = contract.verified ? "✅" : "❌";
        report += `| ${name} | ${contract.address} | ${impl} | ${verified} |\n`;
      }
      
      report += `\n`;
    }
    
    report += `## Verification Commands\n\n`;
    
    for (const result of this.results) {
      report += `### ${CHAIN_CONFIGS[result.chain].name}\n\n`;
      report += "```bash\n";
      
      for (const [name, contract] of Object.entries(result.contracts)) {
        if (contract.implementation) {
          // Upgradeable contract
          report += `npx hardhat verify --network ${result.chain} ${contract.implementation}\n`;
        } else {
          // Regular contract
          report += `npx hardhat verify --network ${result.chain} ${contract.address}\n`;
        }
      }
      
      report += "```\n\n";
    }
    
    fs.writeFileSync(reportPath, report);
    console.log(`\n📊 Deployment report generated: ${reportPath}`);
  }
}

// Main execution
async function main() {
  const args = process.argv.slice(2);
  const deployer = new MultiChainDeployer();
  
  if (args.length === 0) {
    console.log("Usage: npx hardhat run scripts/deployMultiChain.ts --network <network>");
    console.log("Available networks:", Object.keys(CHAIN_CONFIGS).join(", "));
    console.log("\nOr use 'all' to deploy to all configured chains");
    return;
  }
  
  if (args[0] === "all") {
    await deployer.deployToAllChains(Object.keys(CHAIN_CONFIGS));
  } else {
    await deployer.deployToChain(args[0]);
  }
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("Deployment failed:", error);
    process.exit(1);
  });