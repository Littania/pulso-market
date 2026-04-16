// scripts/deploy-disputes.js
// Deploys ChallengeFactory to Polygon Amoy testnet
// 
// Usage:
//   npx hardhat run scripts/deploy-disputes.js --network amoy
//
// After deployment:
//   1. Copy the ChallengeFactory address into frontend/lib/challengeContracts.js
//   2. Verify on Polygonscan: npx hardhat verify --network amoy <FACTORY_ADDRESS> "<USDC_ADDRESS>"

const { ethers } = require("hardhat");

async function main() {
  // ═══════════════════════════════════════════
  // CONFIG — same USDC as your existing markets
  // ═══════════════════════════════════════════
  const USDC_AMOY = "0xACc348EE35c398f0A745488901f7D9C8226e170E";

  const [deployer] = await ethers.getSigners();
  const balance = await ethers.provider.getBalance(deployer.address);

  console.log("");
  console.log("═══════════════════════════════════════════");
  console.log("  PULSO — Dispute System Deployment");
  console.log("═══════════════════════════════════════════");
  console.log("");
  console.log("  Network:    Polygon Amoy (80002)");
  console.log("  Deployer:  ", deployer.address);
  console.log("  Balance:   ", ethers.formatEther(balance), "POL");
  console.log("  USDC:      ", USDC_AMOY);
  console.log("");

  if (balance === 0n) {
    console.error("ERROR: Deployer has no POL. Get testnet POL from faucet.polygon.technology");
    process.exit(1);
  }

  // ═══════════════════════════════════════════
  // STEP 1: Deploy ChallengeFactory
  // ═══════════════════════════════════════════
  console.log("Step 1/3: Deploying ChallengeFactory...");

  const ChallengeFactory = await ethers.getContractFactory("ChallengeFactory");
  const factory = await ChallengeFactory.deploy(USDC_AMOY);
  await factory.waitForDeployment();

  const factoryAddress = await factory.getAddress();
  console.log("  ✓ ChallengeFactory deployed to:", factoryAddress);

  // ═══════════════════════════════════════════
  // STEP 2: Verify deployment
  // ═══════════════════════════════════════════
  console.log("");
  console.log("Step 2/3: Verifying deployment...");

  const owner = await factory.owner();
  const usdc = await factory.usdc();
  const creationFee = await factory.creationFee();
  const minStake = await factory.minStake();
  const maxStake = await factory.maxStake();
  const challengeCount = await factory.getChallengeCount();

  console.log("  ✓ Owner:        ", owner);
  console.log("  ✓ USDC:         ", usdc);
  console.log("  ✓ Creation fee: ", ethers.formatUnits(creationFee, 6), "USDC");
  console.log("  ✓ Min stake:    ", ethers.formatUnits(minStake, 6), "USDC");
  console.log("  ✓ Max stake:    ", ethers.formatUnits(maxStake, 6), "USDC");
  console.log("  ✓ Challenges:   ", challengeCount.toString());

  // ═══════════════════════════════════════════
  // STEP 3: Output config for frontend
  // ═══════════════════════════════════════════
  console.log("");
  console.log("Step 3/3: Frontend config");
  console.log("");
  console.log("═══════════════════════════════════════════");
  console.log("  COPY THIS INTO frontend/lib/challengeContracts.js:");
  console.log("═══════════════════════════════════════════");
  console.log("");
  console.log(`  // Amoy Testnet`);
  console.log(`  80002: {`);
  console.log(`    challengeFactory: "${factoryAddress}",`);
  console.log(`    usdc: "${USDC_AMOY}",`);
  console.log(`  },`);
  console.log("");
  console.log("═══════════════════════════════════════════");
  console.log("  VERIFY ON POLYGONSCAN:");
  console.log("═══════════════════════════════════════════");
  console.log("");
  console.log(`  npx hardhat verify --network amoy ${factoryAddress} "${USDC_AMOY}"`);
  console.log("");
  console.log("  View: https://amoy.polygonscan.com/address/" + factoryAddress);
  console.log("");
  console.log("═══════════════════════════════════════════");
  console.log("  DEPLOYMENT COMPLETE ✓");
  console.log("═══════════════════════════════════════════");

  // ═══════════════════════════════════════════
  // Save deployment info to file
  // ═══════════════════════════════════════════
  const fs = require("fs");
  const deploymentInfo = {
    network: "amoy",
    chainId: 80002,
    deployer: deployer.address,
    challengeFactory: factoryAddress,
    usdc: USDC_AMOY,
    creationFee: ethers.formatUnits(creationFee, 6) + " USDC",
    minStake: ethers.formatUnits(minStake, 6) + " USDC",
    maxStake: ethers.formatUnits(maxStake, 6) + " USDC",
    deployedAt: new Date().toISOString(),
    verifyCommand: `npx hardhat verify --network amoy ${factoryAddress} "${USDC_AMOY}"`,
  };

  const filename = `deployments-disputes-amoy.json`;
  fs.writeFileSync(filename, JSON.stringify(deploymentInfo, null, 2));
  console.log("  Saved deployment info to", filename);
  console.log("");
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("Deployment failed:", error);
    process.exit(1);
  });