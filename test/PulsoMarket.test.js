const { expect } = require("chai");
const { ethers } = require("hardhat");

describe("PULSO Platform", function () {
  let usdc, oracle, factory;
  let owner, alice, bob, resolver;
  const USDC_DECIMALS = 6;
  const parseUSDC = (amount) => ethers.parseUnits(amount.toString(), USDC_DECIMALS);

  beforeEach(async function () {
    [owner, alice, bob, resolver] = await ethers.getSigners();

    // Deploy MockUSDC
    const MockUSDC = await ethers.getContractFactory("MockUSDC");
    usdc = await MockUSDC.deploy();

    // Deploy Oracle
    const Oracle = await ethers.getContractFactory("PulsoOracle");
    oracle = await Oracle.deploy();

    // Deploy Factory
    const Factory = await ethers.getContractFactory("PulsoFactory");
    factory = await Factory.deploy(await usdc.getAddress(), await oracle.getAddress());

    // Link oracle to factory
    await oracle.setFactory(await factory.getAddress());

    // Mint USDC to test accounts
    await usdc.mint(owner.address, parseUSDC(1000000));
    await usdc.mint(alice.address, parseUSDC(100000));
    await usdc.mint(bob.address, parseUSDC(100000));

    // Approve factory
    await usdc.approve(await factory.getAddress(), parseUSDC(1000000));
    await usdc.connect(alice).approve(await factory.getAddress(), parseUSDC(100000));
  });

  // ============ FACTORY TESTS ============

  describe("PulsoFactory", function () {
    it("should deploy with correct configuration", async function () {
      expect(await factory.owner()).to.equal(owner.address);
      expect(await factory.oracle()).to.equal(await oracle.getAddress());
      expect(await factory.getMarketCount()).to.equal(0);
    });

    it("should create a market", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30; // 30 days
      const liquidity = parseUSDC(100);

      const tx = await factory.createMarket(
        "Will BTC hit $200K?",
        "Crypto",
        endTime,
        liquidity
      );

      const receipt = await tx.wait();
      expect(await factory.getMarketCount()).to.equal(1);

      const marketAddress = (await factory.getAllMarkets())[0];
      expect(await factory.isMarket(marketAddress)).to.be.true;
    });

    it("should reject market creation from non-creator", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      await expect(
        factory.connect(bob).createMarket("Test?", "Test", endTime, parseUSDC(100))
      ).to.be.revertedWith("Not authorized");
    });

    it("should reject empty question", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      await expect(
        factory.createMarket("", "Test", endTime, parseUSDC(100))
      ).to.be.revertedWith("Empty question");
    });

    it("should reject insufficient liquidity", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      await expect(
        factory.createMarket("Test?", "Test", endTime, parseUSDC(5))
      ).to.be.revertedWith("Below min liquidity");
    });

    it("should add and remove creators", async function () {
      await factory.addCreator(alice.address);
      expect(await factory.isCreator(alice.address)).to.be.true;

      await factory.removeCreator(alice.address);
      expect(await factory.isCreator(alice.address)).to.be.false;
    });

    it("should paginate markets", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      for (let i = 0; i < 5; i++) {
        await factory.createMarket(`Q${i}?`, "Test", endTime, parseUSDC(10));
      }

      const page1 = await factory.getMarkets(0, 3);
      expect(page1.length).to.equal(3);

      const page2 = await factory.getMarkets(3, 3);
      expect(page2.length).to.equal(2);
    });
  });

  // ============ MARKET TESTS ============

  describe("PulsoMarket", function () {
    let market;

    beforeEach(async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      await factory.createMarket(
        "Will BTC hit $200K?",
        "Crypto",
        endTime,
        parseUSDC(1000)
      );
      const marketAddress = (await factory.getAllMarkets())[0];
      market = await ethers.getContractAt("PulsoMarket", marketAddress);

      // Approve market for alice and bob
      await usdc.connect(alice).approve(marketAddress, parseUSDC(100000));
      await usdc.connect(bob).approve(marketAddress, parseUSDC(100000));
    });

    it("should initialize with 50/50 odds", async function () {
      const yesPrice = await market.getPriceYes();
      // Should be approximately 500000 (50%)
      expect(yesPrice).to.be.closeTo(parseUSDC(0.5), parseUSDC(0.01));
    });

    it("should return correct market info", async function () {
      const info = await market.getMarketInfo();
      // getMarketInfo returns a positional tuple:
      // [0] question, [1] category, [2] endTime, [3] priceYes, [4] priceNo,
      // [5] totalVolume, [6] totalLiquidity, [7] state, [8] outcome
      expect(info[0]).to.equal("Will BTC hit $200K?");
      expect(info[1]).to.equal("Crypto");
      expect(info[7]).to.equal(0); // ACTIVE
    });

    it("should allow buying YES shares", async function () {
      const buyAmount = parseUSDC(100);
      const balanceBefore = await usdc.balanceOf(alice.address);

      const tx = await market.connect(alice).buyShares(true, buyAmount, 0);
      await tx.wait();

      const pos = await market.getPosition(alice.address);
      // getPosition returns [yes, no]
      expect(pos[0]).to.be.gt(0);

      // YES price should increase after buying YES
      const yesPrice = await market.getPriceYes();
      expect(yesPrice).to.be.gt(parseUSDC(0.5));
    });

    it("should allow buying NO shares", async function () {
      const buyAmount = parseUSDC(100);

      await market.connect(bob).buyShares(false, buyAmount, 0);

      const pos = await market.getPosition(bob.address);
      // getPosition returns [yes, no]
      expect(pos[1]).to.be.gt(0);

      // NO price should increase (YES price decreases)
      const yesPrice = await market.getPriceYes();
      expect(yesPrice).to.be.lt(parseUSDC(0.5));
    });

    it("should allow selling shares", async function () {
      // Buy first
      await market.connect(alice).buyShares(true, parseUSDC(100), 0);
      const pos = await market.getPosition(alice.address);
      const shares = pos[0]; // yes shares

      // Sell half
      const halfShares = shares / 2n;
      const balanceBefore = await usdc.balanceOf(alice.address);

      await market.connect(alice).sellShares(true, halfShares, 0);

      const balanceAfter = await usdc.balanceOf(alice.address);
      expect(balanceAfter).to.be.gt(balanceBefore);

      const posAfter = await market.getPosition(alice.address);
      expect(posAfter[0]).to.be.closeTo(shares - halfShares, 1n);
    });

    it("should reject selling more shares than owned", async function () {
      await market.connect(alice).buyShares(true, parseUSDC(100), 0);

      await expect(
        market.connect(alice).sellShares(true, parseUSDC(10000), 0)
      ).to.be.revertedWith("insufficient YES");
    });

    it("should enforce slippage protection", async function () {
      // Try to buy with impossibly high minimum shares
      await expect(
        market.connect(alice).buyShares(true, parseUSDC(10), parseUSDC(1000))
      ).to.be.revertedWith("slippage");
    });

    it("should collect fees on trades", async function () {
      await market.connect(alice).buyShares(true, parseUSDC(1000), 0);
      const fees = await market.accumulatedFees();
      // 1.5% of 1000 = 15 USDC
      expect(fees).to.be.closeTo(parseUSDC(15), parseUSDC(1));
    });

    it("should track volume", async function () {
      await market.connect(alice).buyShares(true, parseUSDC(500), 0);
      await market.connect(bob).buyShares(false, parseUSDC(300), 0);

      const volume = await market.totalVolume();
      expect(volume).to.equal(parseUSDC(800));
    });

    it("should provide accurate estimates", async function () {
      const buyAmount = parseUSDC(100);
      const estimate = await market.estimateBuy(true, buyAmount);

      await market.connect(alice).buyShares(true, buyAmount, 0);
      const pos = await market.getPosition(alice.address);

      // Estimate should match actual shares received
      expect(pos[0]).to.equal(estimate);
    });
  });

  // ============ ORACLE & RESOLUTION TESTS ============

  describe("Resolution Flow", function () {
    let market, marketAddress;

    beforeEach(async function () {
      // Create market that ends in 3 hours (must be > 1 hour from now)
      const block = await ethers.provider.getBlock("latest");
      const endTime = block.timestamp + 7200;
      await factory.createMarket(
        "Test resolution?",
        "Test",
        endTime,
        parseUSDC(1000)
      );
      marketAddress = (await factory.getAllMarkets())[0];
      market = await ethers.getContractAt("PulsoMarket", marketAddress);

      await usdc.connect(alice).approve(marketAddress, parseUSDC(100000));
      await usdc.connect(bob).approve(marketAddress, parseUSDC(100000));

      // Alice buys YES, Bob buys NO
      await market.connect(alice).buyShares(true, parseUSDC(500), 0);
      await market.connect(bob).buyShares(false, parseUSDC(300), 0);
    });

    it("should allow oracle to propose outcome", async function () {
      await oracle.proposeOutcome(marketAddress, true);
      const req = await oracle.getRequest(marketAddress);
      expect(req.proposed).to.be.true;
      expect(req._outcome).to.be.true;
    });

    it("should emergency resolve and allow claims", async function () {
      // Fast forward past end time
      await ethers.provider.send("evm_increaseTime", [7201]);
      await ethers.provider.send("evm_mine", []);

      // Emergency resolve as YES
      await oracle.emergencyFinalize(marketAddress, true);

      const state = await market.state();
      expect(state).to.equal(2); // RESOLVED

      // Alice (YES holder) claims winnings
      const aliceBalanceBefore = await usdc.balanceOf(alice.address);
      await market.connect(alice).claimWinnings();
      const aliceBalanceAfter = await usdc.balanceOf(alice.address);

      expect(aliceBalanceAfter).to.be.gt(aliceBalanceBefore);

      // Bob (NO holder) gets nothing
      await expect(
        market.connect(bob).claimWinnings()
      ).to.be.revertedWith("nothing to claim");
    });

    it("should allow factory owner to emergency resolve", async function () {
      await factory.resolveMarket(marketAddress, false);
      expect(await market.state()).to.equal(2);
      expect(await market.outcome()).to.be.false;
    });
  });

  // ============ FEE COLLECTION TESTS ============

  describe("Fee Collection", function () {
    it("should allow owner to collect fees", async function () {
      const endTime = Math.floor(Date.now() / 1000) + 86400 * 30;
      await factory.createMarket("Fee test?", "Test", endTime, parseUSDC(1000));
      const marketAddress = (await factory.getAllMarkets())[0];
      const market = await ethers.getContractAt("PulsoMarket", marketAddress);

      // Generate fees through trading
      await usdc.connect(alice).approve(marketAddress, parseUSDC(100000));
      await market.connect(alice).buyShares(true, parseUSDC(1000), 0);

      const feesBefore = await market.accumulatedFees();
      expect(feesBefore).to.be.gt(0);

      const treasuryBalanceBefore = await usdc.balanceOf(owner.address);
      await factory.collectFees(marketAddress);
      const treasuryBalanceAfter = await usdc.balanceOf(owner.address);

      expect(treasuryBalanceAfter).to.be.gt(treasuryBalanceBefore);
    });
  });
});
