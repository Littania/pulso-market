const hre = require("hardhat");

// ═══════════════════════════════════════════
// PULSO — Bulk Market Creator
// ═══════════════════════════════════════════
// Run: npx hardhat run scripts/create-markets.js --network amoy
//
// Edit the MARKETS array below to add/change markets.
// Each market needs: question, category, daysUntilEnd, liquidity (USDC)

const FACTORY_ADDRESS = "0x139C3690b797f436DFb11dB20D00f9b9eC6284Cd";
const USDC_ADDRESS = "0x95Ee31ab823cA9521D8FcdCB5348c1B90472C067";

// ── MARKETS TO CREATE ──
// Liquidity = how much USDC to seed each market (higher = less slippage)
// Minimum: 10 USDC. Recommended: 50-100 USDC for test, 500+ for production
const DEFAULT_LIQUIDITY = 50; // USDC per market

const MARKETS = [
  // ═══ CRYPTO ═══
  { question: "Will Bitcoin exceed $200K by end of 2026?", category: "Crypto", daysUntilEnd: 290 },
  { question: "Will Ethereum reach $10,000 in 2026?", category: "Crypto", daysUntilEnd: 290 },
  { question: "Will Solana flip Ethereum in market cap by 2027?", category: "Crypto", daysUntilEnd: 450 },
  { question: "Will a new Layer 1 enter top 5 by market cap in 2026?", category: "Crypto", daysUntilEnd: 290 },
  { question: "Will Bitcoin dominance drop below 40% in 2026?", category: "Crypto", daysUntilEnd: 290 },
  { question: "Will there be a major CEX collapse (top 10) in 2026?", category: "Crypto", daysUntilEnd: 290 },

  // ═══ POLITICS ═══
  { question: "Russia legalizes retail crypto trading by July 2026?", category: "Politics", daysUntilEnd: 120 },
  { question: "Will Ukraine and Russia reach a ceasefire by end of 2026?", category: "Politics", daysUntilEnd: 290 },
  { question: "Will Kazakhstan hold early presidential elections in 2026?", category: "Politics", daysUntilEnd: 290 },
  { question: "Will the EU impose new sanctions on Russia in Q3 2026?", category: "Politics", daysUntilEnd: 200 },
  { question: "Will China announce a Taiwan reunification timeline by 2027?", category: "Politics", daysUntilEnd: 450 },
  { question: "Will Trump announce 2028 presidential run by end of 2026?", category: "Politics", daysUntilEnd: 290 },

  // ═══ FINANCE ═══
  { question: "Will the Fed cut rates below 3% in 2026?", category: "Finance", daysUntilEnd: 290 },
  { question: "Will S&P 500 reach 7000 by end of 2026?", category: "Finance", daysUntilEnd: 290 },
  { question: "Will Tesla stock exceed $500 by December 2026?", category: "Finance", daysUntilEnd: 290 },
  { question: "Will gold reach $3,500/oz in 2026?", category: "Finance", daysUntilEnd: 290 },
  { question: "Will the US Dollar Index (DXY) drop below 95 in 2026?", category: "Finance", daysUntilEnd: 290 },
  { question: "Will a BRICS currency be officially launched by 2027?", category: "Finance", daysUntilEnd: 450 },

  // ═══ TECH ═══
  { question: "Will AI pass the Turing test convincingly in 2026?", category: "Tech", daysUntilEnd: 290 },
  { question: "Will Apple release AR glasses in 2026?", category: "Tech", daysUntilEnd: 290 },
  { question: "Will OpenAI reach $10B annual revenue by end of 2026?", category: "Tech", daysUntilEnd: 290 },
  { question: "Will self-driving taxis operate in 10+ US cities by end of 2026?", category: "Tech", daysUntilEnd: 290 },
  { question: "Will Elon Musk step down as CEO of any of his companies in 2026?", category: "Tech", daysUntilEnd: 290 },
  { question: "Will a quantum computer break RSA-2048 encryption by 2027?", category: "Tech", daysUntilEnd: 450 },

  // ═══ SPORTS ═══
  { question: "Will Real Madrid win Champions League 2025-26?", category: "Sports", daysUntilEnd: 90 },
  { question: "Will Manchester City win the Premier League 2025-26?", category: "Sports", daysUntilEnd: 80 },
  { question: "Will Lionel Messi retire from professional football in 2026?", category: "Sports", daysUntilEnd: 290 },
  { question: "Will the 2026 FIFA World Cup final feature a South American team?", category: "Sports", daysUntilEnd: 200 },
  { question: "Will a UFC fighter from the CIS region become champion in 2026?", category: "Sports", daysUntilEnd: 290 },
  { question: "Will Khabib Nurmagomedov come out of retirement by 2027?", category: "Sports", daysUntilEnd: 450 },
];

async function main() {
  const [deployer] = await hre.ethers.getSigners();

  console.log("═══════════════════════════════════════════");
  console.log("  PULSO — Bulk Market Creator");
  console.log("═══════════════════════════════════════════");
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Factory:  ${FACTORY_ADDRESS}`);
  console.log(`USDC:     ${USDC_ADDRESS}`);
  console.log(`Markets:  ${MARKETS.length}`);
  console.log(`Liquidity: ${DEFAULT_LIQUIDITY} USDC each`);
  console.log(`Total USDC needed: ${MARKETS.length * DEFAULT_LIQUIDITY}`);
  console.log("───────────────────────────────────────────\n");

  const factory = await hre.ethers.getContractAt("PulsoFactory", FACTORY_ADDRESS);
  const usdc = await hre.ethers.getContractAt("MockUSDC", USDC_ADDRESS);

  // Check USDC balance
  const balance = await usdc.balanceOf(deployer.address);
  const needed = hre.ethers.parseUnits((MARKETS.length * DEFAULT_LIQUIDITY).toString(), 6);
  console.log(`USDC Balance: ${hre.ethers.formatUnits(balance, 6)}`);
  console.log(`USDC Needed:  ${hre.ethers.formatUnits(needed, 6)}`);

  if (balance < needed) {
    console.log("\n⚠️  Not enough USDC. Minting more...");
    const mintTx = await usdc.mint(deployer.address, needed * 2n);
    await mintTx.wait();
    console.log("✓ Minted additional USDC\n");
  }

  // Approve factory
  console.log("Approving USDC for factory...");
  const approveTx = await usdc.approve(FACTORY_ADDRESS, needed * 2n);
  await approveTx.wait();
  console.log("✓ Approved\n");

  // Create markets
  let created = 0;
  let failed = 0;

  for (let i = 0; i < MARKETS.length; i++) {
    const m = MARKETS[i];
    const liquidity = hre.ethers.parseUnits((m.liquidity || DEFAULT_LIQUIDITY).toString(), 6);
    const endTime = Math.floor(Date.now() / 1000) + m.daysUntilEnd * 86400;

    try {
      process.stdout.write(`[${i + 1}/${MARKETS.length}] ${m.category.padEnd(10)} "${m.question.substring(0, 50)}..." `);
      const tx = await factory.createMarket(m.question, m.category, endTime, liquidity);
      await tx.wait();
      console.log("✓");
      created++;
    } catch (err) {
      console.log(`✗ ${err.message.substring(0, 60)}`);
      failed++;
    }
  }

  // Summary
  console.log("\n═══════════════════════════════════════════");
  console.log(`  DONE: ${created} created, ${failed} failed`);
  console.log("═══════════════════════════════════════════");

  // Print all markets
  const count = await factory.getMarketCount();
  console.log(`\nTotal markets on platform: ${count}`);
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error("Failed:", error);
    process.exit(1);
  });