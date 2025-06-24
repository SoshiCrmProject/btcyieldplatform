// scripts/verifyContracts.ts
import { run, network } from "hardhat";
import * as fs from "fs";
import * as path from "path";
import axios from "axios";

interface ContractInfo {
  name: string;
  address: string;
  implementation?: string;
  constructorArgs?: any[];
  libraries?: { [key: string]: string };
}

interface VerificationResult {
  contract: string;
  address: string;
  status: "success" | "failed" | "already_verified";
  message?: string;
  explorerUrl?: string;
}

class ContractVerifier {
  private results: VerificationResult[] = [];
  private explorerApiKeys: { [network: string]: string } = {
    ethereum: process.env.ETHERSCAN_API_KEY || "",
    arbitrum: process.env.ARBISCAN_API_KEY || "",
    optimism: process.env.OPTIMISTIC_ETHERSCAN_API_KEY || "",
    polygon: process.env.POLYGONSCAN_API_KEY || "",
    base: process.env.BASESCAN_API_KEY || "",
    bsc: process.env.BSCSCAN_API_KEY || ""
  };

  private explorerUrls: { [network: string]: string } = {
    ethereum: "https://etherscan.io",
    arbitrum: "https://arbiscan.io",
    optimism: "https://optimistic.etherscan.io",
    polygon: "https://polygonscan.com",
    base: "https://basescan.org",
    bsc: "https://bscscan.com"
  };

  async verifyContract(contract: ContractInfo): Promise<VerificationResult> {
    console.log(`\n🔍 Verifying ${contract.name} at ${contract.address}...`);

    const result: VerificationResult = {
      contract: contract.name,
      address: contract.address,
      status: "failed"
    };

    try {
      // Check if already verified
      const isVerified = await this.checkIfVerified(contract.address);
      if (isVerified) {
        result.status = "already_verified";
        result.message = "Contract is already verified";
        result.explorerUrl = `${this.explorerUrls[network.name]}/address/${contract.address}#code`;
        console.log(`✅ ${contract.name} is already verified`);
        return result;
      }

      // Prepare verification arguments
      const verifyArgs: any = {
        address: contract.implementation || contract.address,
        constructorArguments: contract.constructorArgs || []
      };

      if (contract.libraries) {
        verifyArgs.libraries = contract.libraries;
      }

      // Run verification
      await run("verify:verify", verifyArgs);

      result.status = "success";
      result.explorerUrl = `${this.explorerUrls[network.name]}/address/${contract.address}#code`;
      console.log(`✅ ${contract.name} verified successfully`);

    } catch (error: any) {
      if (error.message.includes("Already Verified")) {
        result.status = "already_verified";
        result.message = "Contract is already verified";
        result.explorerUrl = `${this.explorerUrls[network.name]}/address/${contract.address}#code`;
        console.log(`✅ ${contract.name} is already verified`);
      } else {
        result.status = "failed";
        result.message = error.message;
        console.error(`❌ Failed to verify ${contract.name}: ${error.message}`);
      }
    }

    this.results.push(result);
    return result;
  }

  async checkIfVerified(address: string): Promise<boolean> {
    const apiKey = this.explorerApiKeys[network.name];
    if (!apiKey) return false;

    const apiUrl = this.getApiUrl(network.name);
    if (!apiUrl) return false;

    try {
      const response = await axios.get(apiUrl, {
        params: {
          module: "contract",
          action: "getabi",
          address: address,
          apikey: apiKey
        }
      });

      return response.data.status === "1";
    } catch (error) {
      return false;
    }
  }

  getApiUrl(networkName: string): string {
    const apiUrls: { [key: string]: string } = {
      ethereum: "https://api.etherscan.io/api",
      arbitrum: "https://api.arbiscan.io/api",
      optimism: "https://api-optimistic.etherscan.io/api",
      polygon: "https://api.polygonscan.com/api",
      base: "https://api.basescan.org/api",
      bsc: "https://api.bscscan.com/api"
    };

    return apiUrls[networkName] || "";
  }

  async verifyFromDeployment(deploymentFile: string): Promise<void> {
    console.log(`📄 Loading deployment data from ${deploymentFile}...`);
    
    const deploymentPath = path.join(__dirname, "../deployments", deploymentFile);
    if (!fs.existsSync(deploymentPath)) {
      throw new Error(`Deployment file not found: ${deploymentPath}`);
    }

    const deployment = JSON.parse(fs.readFileSync(deploymentPath, "utf8"));
    console.log(`🌐 Verifying contracts on ${deployment.chain} (Chain ID: ${deployment.chainId})`);

    // Prepare contracts for verification
    const contracts: ContractInfo[] = [];

    // BTCYToken
    if (deployment.contracts.BTCYToken) {
      contracts.push({
        name: "BTCYToken",
        address: deployment.contracts.BTCYToken.address,
        constructorArgs: [deployment.deployer] // Treasury address
      });
    }

    // LiquidStakingToken (Proxy and Implementation)
    if (deployment.contracts.LiquidStakingToken) {
      // Verify implementation
      contracts.push({
        name: "LiquidStakingToken",
        address: deployment.contracts.LiquidStakingToken.implementation
      });

      // Verify proxy - requires special handling
      contracts.push({
        name: "TransparentUpgradeableProxy",
        address: deployment.contracts.LiquidStakingToken.address,
        constructorArgs: [
          deployment.contracts.LiquidStakingToken.implementation,
          deployment.deployer, // Initial admin
          "0x" // Initialize data
        ]
      });
    }

    // BTCStakingVault (Proxy and Implementation)
    if (deployment.contracts.BTCStakingVault) {
      contracts.push({
        name: "BTCStakingVault",
        address: deployment.contracts.BTCStakingVault.implementation
      });
    }

    // Treasury
    if (deployment.contracts.Treasury) {
      contracts.push({
        name: "Treasury",
        address: deployment.contracts.Treasury.address,
        constructorArgs: [
          deployment.deployer, // Guardian
          2, // Required approvals
          "100000000000" // Daily limit (1000 BTC in satoshis)
        ]
      });
    }

    // InsuranceFund
    if (deployment.contracts.InsuranceFund) {
      contracts.push({
        name: "InsuranceFund",
        address: deployment.contracts.InsuranceFund.address,
        constructorArgs: [
          deployment.contracts.MockBTC?.address || "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599", // BTC token
          deployment.contracts.BTCStakingVault.address
        ]
      });
    }

    // LendingStrategy
    if (deployment.contracts.LendingStrategy) {
      contracts.push({
        name: "LendingStrategy",
        address: deployment.contracts.LendingStrategy.address,
        constructorArgs: [
          deployment.contracts.BTCStakingVault.address,
          deployment.contracts.MockBTC?.address || "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599",
          "0x0000000000000000000000000000000000000000", // Lending pool
          "0x0000000000000000000000000000000000000000", // aToken
          "0x0000000000000000000000000000000000000000", // Reward token
          "0x0000000000000000000000000000000000000000"  // Router
        ]
      });
    }

    // PriceOracle
    if (deployment.contracts.PriceOracle) {
      contracts.push({
        name: "PriceOracle",
        address: deployment.contracts.PriceOracle.address
      });
    }

    // BTCYieldBridge
    if (deployment.contracts.BTCYieldBridge) {
      contracts.push({
        name: "BTCYieldBridge",
        address: deployment.contracts.BTCYieldBridge.address,
        constructorArgs: [
          deployment.contracts.LiquidStakingToken.address,
          deployment.contracts.Treasury.address,
          3, // Required validations
          "100000000000" // Daily limit
        ]
      });
    }

    // MockBTC (if deployed)
    if (deployment.contracts.MockBTC) {
      contracts.push({
        name: "MockBTC",
        address: deployment.contracts.MockBTC.address,
        constructorArgs: ["Mock Bitcoin", "mBTC"]
      });
    }

    // Verify all contracts
    for (const contract of contracts) {
      await this.verifyContract(contract);
      // Add delay to avoid rate limiting
      await new Promise(resolve => setTimeout(resolve, 5000));
    }

    // Generate verification report
    await this.generateReport(deployment.chain);
  }

  async generateReport(chain: string): Promise<void> {
    const reportPath = path.join(__dirname, "../deployments", `verification-report-${chain}.md`);
    
    let report = `# Contract Verification Report - ${chain}\n\n`;
    report += `Generated: ${new Date().toISOString()}\n\n`;
    report += `Network: ${network.name}\n\n`;
    
    report += `## Results\n\n`;
    report += `| Contract | Address | Status | Explorer |\n`;
    report += `|----------|---------|--------|----------|\n`;
    
    for (const result of this.results) {
      const status = result.status === "success" ? "✅ Verified" : 
                     result.status === "already_verified" ? "✅ Already Verified" : 
                     "❌ Failed";
      const explorerLink = result.explorerUrl ? `[View](${result.explorerUrl})` : "N/A";
      report += `| ${result.contract} | ${result.address} | ${status} | ${explorerLink} |\n`;
    }
    
    report += `\n## Failed Verifications\n\n`;
    
    const failures = this.results.filter(r => r.status === "failed");
    if (failures.length === 0) {
      report += "All contracts verified successfully! 🎉\n";
    } else {
      for (const failure of failures) {
        report += `### ${failure.contract}\n`;
        report += `- Address: ${failure.address}\n`;
        report += `- Error: ${failure.message}\n\n`;
      }
    }
    
    fs.writeFileSync(reportPath, report);
    console.log(`\n📊 Verification report saved to: ${reportPath}`);
  }

  async verifyAllChains(): Promise<void> {
    const deploymentsDir = path.join(__dirname, "../deployments");
    const files = fs.readdirSync(deploymentsDir);
    
    const latestFiles = files.filter(f => f.endsWith("-latest.json"));
    
    for (const file of latestFiles) {
      const chain = file.replace("-latest.json", "");
      console.log(`\n🔄 Processing ${chain}...`);
      
      try {
        await this.verifyFromDeployment(file);
      } catch (error) {
        console.error(`Failed to verify contracts on ${chain}:`, error);
      }
      
      this.results = []; // Reset results for next chain
    }
  }

  // Specialized verification for complex contracts
  async verifyComplexContract(
    contractName: string,
    address: string,
    additionalArgs?: any
  ): Promise<void> {
    console.log(`\n🔧 Custom verification for ${contractName}...`);

    switch (contractName) {
      case "TimelockController":
        await this.verifyTimelockController(address, additionalArgs);
        break;
      case "BTCYieldGovernor":
        await this.verifyGovernor(address, additionalArgs);
        break;
      case "ArbitrageStrategy":
        await this.verifyArbitrageStrategy(address, additionalArgs);
        break;
      default:
        console.log(`No custom verification for ${contractName}`);
    }
  }

  private async verifyTimelockController(address: string, args: any): Promise<void> {
    await run("verify:verify", {
      address: address,
      constructorArguments: [
        args.delay || 172800, // 2 days
        args.proposers || [],
        args.executors || [],
        args.admin
      ]
    });
  }

  private async verifyGovernor(address: string, args: any): Promise<void> {
    await run("verify:verify", {
      address: address,
      constructorArguments: [
        args.token,
        args.timelock,
        args.votingDelay || 1,
        args.votingPeriod || 50400,
        args.proposalThreshold || "100000000000000000000000"
      ]
    });
  }

  private async verifyArbitrageStrategy(address: string, args: any): Promise<void> {
    await run("verify:verify", {
      address: address,
      constructorArguments: [
        args.vault,
        args.want
      ]
    });
  }
}

// Utility functions
async function verifyProxyAdmin(proxyAdminAddress: string): Promise<void> {
  console.log(`\n🔐 Verifying ProxyAdmin at ${proxyAdminAddress}...`);
  
  try {
    await run("verify:verify", {
      address: proxyAdminAddress,
      contract: "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol:ProxyAdmin"
    });
    console.log("✅ ProxyAdmin verified");
  } catch (error) {
    console.error("❌ Failed to verify ProxyAdmin:", error);
  }
}

// Main execution
async function main() {
  const verifier = new ContractVerifier();
  const args = process.argv.slice(2);
  
  if (args.length === 0) {
    console.log("Usage:");
    console.log("  Verify specific deployment: npx hardhat run scripts/verifyContracts.ts <deployment-file>");
    console.log("  Verify all chains: npx hardhat run scripts/verifyContracts.ts --all");
    console.log("  Verify single contract: npx hardhat run scripts/verifyContracts.ts --contract <name> <address>");
    return;
  }
  
  if (args[0] === "--all") {
    await verifier.verifyAllChains();
  } else if (args[0] === "--contract") {
    const contractName = args[1];
    const address = args[2];
    await verifier.verifyContract({
      name: contractName,
      address: address
    });
  } else {
    await verifier.verifyFromDeployment(args[0]);
  }
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("Verification failed:", error);
    process.exit(1);
  });