const hre = require("hardhat");

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const network = hre.network.name;

  console.log("═══════════════════════════════════════════");
  console.log("  PULSO Platform Deployment");
  console.log("═══════════════════════════════════════════");
  console.log(`Network:  ${network}`);
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Balance:  ${hre.ethers.formatEther(await deployer.provider.getBalance(deployer.address))} MATIC`);
  console.log("───────────────────────────────────────────");

  let usdcAddress;

  // ── Step 1: USDC ──
  if (network === "polygon") {
    // Polygon mainnet USDC (Circle official)
    usdcAddress = "0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359";
    console.log(`\n[1/4] Using Polygon USDC: ${usdcAddress}`);
  } else {
    // Local / Amoy / any testnet — deploy MockUSDC
    console.log("\n[1/4] Deploying MockUSDC...");
    const MockUSDC = await hre.ethers.getContractFactory("MockUSDC");
    const mockUsdc = await MockUSDC.deploy();
    await mockUsdc.waitForDeployment();
    usdcAddress = await mockUsdc.getAddress();
    console.log(`  ✓ MockUSDC: ${usdcAddress}`);

    // Mint 1M test USDC to deployer
    await mockUsdc.mint(deployer.address, hre.ethers.parseUnits("1000000", 6));
    console.log("  ✓ Minted 1,000,000 USDC to deployer");
  }

  // ── Step 2: Deploy Oracle ──
  console.log("\n[2/4] Deploying PulsoOracle...");
  const Oracle = await hre.ethers.getContractFactory("PulsoOracle");
  const oracle = await Oracle.deploy();
  await oracle.waitForDeployment();
  const oracleAddress = await oracle.getAddress();
  console.log(`  ✓ PulsoOracle: ${oracleAddress}`);

  // ── Step 3: Deploy Factory ──
  console.log("\n[3/4] Deploying PulsoFactory...");
  const Factory = await hre.ethers.getContractFactory("PulsoFactory");
  const factory = await Factory.deploy(usdcAddress, oracleAddress);
  await factory.waitForDeployment();
  const factoryAddress = await factory.getAddress();
  console.log(`  ✓ PulsoFactory: ${factoryAddress}`);

  // ── Step 4: Link Oracle to Factory ──
  console.log("\n[4/4] Linking Oracle → Factory...");
  await oracle.setFactory(factoryAddress);
  console.log("  ✓ Oracle linked to Factory");

  // ── Summary ──
  console.log("\n═══════════════════════════════════════════");
  console.log("  DEPLOYMENT COMPLETE");
  console.log("═══════════════════════════════════════════");
  console.log(`  USDC:          ${usdcAddress}`);
  console.log(`  PulsoOracle:   ${oracleAddress}`);
  console.log(`  PulsoFactory:  ${factoryAddress}`);
  console.log("═══════════════════════════════════════════");

  // Save addresses
  const fs = require("fs");
  const addresses = {
    network,
    usdc: usdcAddress,
    oracle: oracleAddress,
    factory: factoryAddress,
    deployer: deployer.address,
    deployedAt: new Date().toISOString(),
  };

  fs.writeFileSync(
    `./deployments-${network}.json`,
    JSON.stringify(addresses, null, 2)
  );
  console.log(`\n  Addresses saved to deployments-${network}.json`);

  // Verification instructions for public networks
  if (network === "polygon" || network === "amoy") {
    console.log("\n───────────────────────────────────────────");
    console.log("  VERIFY CONTRACTS:");
    console.log(`  npx hardhat verify --network ${network} ${oracleAddress}`);
    console.log(`  npx hardhat verify --network ${network} ${factoryAddress} "${usdcAddress}" "${oracleAddress}"`);
    console.log("───────────────────────────────────────────");
  }
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("Deployment failed:", error);
    process.exit(1);
  });