// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {CompoundV2Actions} from "../../src/defi/compound/CompoundV2Actions.sol";
import {
    ICToken,
    ICErc20,
    IComptroller,
    ICompoundOracle,
    IJumpRateModel
} from "../../src/defi/interfaces/ICompoundV2.sol";

contract CompoundV2ActionsForkTest is ForkBase {
    IComptroller internal constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    address internal constant CETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address internal constant CUSDC = 0x39AA39c021dfbaE8faC545936693aC917d5E7563;
    /// @dev 그 밖의 주요 cToken (underlying() 으로 확인). 모두 소수 8자리.
    address internal constant CDAI = 0x5d3a536E4D6DbD6114cc1Ead35777bAB948E3643;
    address internal constant CUSDT = 0xf650C3d88D12dB855b8bf7D11Be6C55A4e07dCC9;
    address internal constant CWBTC = 0xccF4429DB6322D5C611ee964527D42E5d685DD6a; // cWBTC2 (2020 재배포판)

    /// @dev Comptroller 와 cToken 의 admin. 거버넌스 제안이 통과하면 이 Timelock 이 실행한다.
    address internal constant TIMELOCK = 0x6d903f6003cca6255D85CcA4D3B5E5146dC33925;

    uint256 internal constant BLOCKS_PER_YEAR = 2_628_000;

    CompoundV2Actions internal borrower;
    address internal oracle;

    bool internal cEthMintWasPaused;
    bool internal cUsdcMintWasPaused;
    bool internal cUsdcBorrowWasPaused;
    uint256 internal cUsdcReserveFactorOnMainnet;

    function setUp() public {
        _fork();
        oracle = COMPTROLLER.oracle();

        // 메인넷 V2 는 폐지 단계라 mint/borrow 가 멈춰 있다. 실제 상태를 기록해 두고
        // 거버넌스 권한으로 풀어 폐지 이전의 동작을 재현한다.
        cEthMintWasPaused = COMPTROLLER.mintGuardianPaused(CETH);
        cUsdcMintWasPaused = COMPTROLLER.mintGuardianPaused(CUSDC);
        cUsdcBorrowWasPaused = COMPTROLLER.borrowGuardianPaused(CUSDC);
        cUsdcReserveFactorOnMainnet = ICToken(CUSDC).reserveFactorMantissa();

        vm.startPrank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, false);
        COMPTROLLER._setMintPaused(CUSDC, false);
        COMPTROLLER._setBorrowPaused(CUSDC, false);
        vm.stopPrank();

        borrower = new CompoundV2Actions();
        vm.deal(address(borrower), 100 ether);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _price(address cToken) internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(cToken);
    }

    /// @dev Compound 가 읽는 ETH 가격을 바꾼다. 오라클의 getUnderlyingPrice(cETH) 결과만 가로챈다.
    function _mockEthPrice(uint256 newPrice) internal {
        vm.mockCall(
            oracle, abi.encodeCall(ICompoundOracle.getUnderlyingPrice, (CETH)), abi.encode(newPrice)
        );
    }

    /// @dev USD(18자리) → USDC 수량(6자리)
    function _usdcFor(uint256 usd) internal view returns (uint256) {
        return usd * 1e18 / _price(CUSDC);
    }

    /// @dev 담보 10 ETH, 예치가치의 bps 만큼 USDC 를 빌린 포지션.
    function _openPosition(uint256 debtBps) internal returns (uint256 borrowed) {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrowed = _usdcFor(borrower.accountData().supplyValue * debtBps / 10_000);
        borrower.borrow(CUSDC, borrowed);
    }

    function _cf(address cToken) internal view returns (uint256 cf) {
        (, cf,) = COMPTROLLER.markets(cToken);
    }

    /*//////////////////////////////////////////////////////////////
                         메인넷 상태와 파라미터
    //////////////////////////////////////////////////////////////*/

    function test_Setup_MarketsWerePausedOnMainnet() public view {
        assertTrue(cEthMintWasPaused, "cETH mint paused on mainnet");
        assertTrue(cUsdcMintWasPaused, "cUSDC mint paused on mainnet");
        assertTrue(cUsdcBorrowWasPaused, "cUSDC borrow paused on mainnet");
        assertEq(cUsdcReserveFactorOnMainnet, 1e18, "reserve factor 100% -> suppliers earn 0");

        assertEq(_cf(CETH), 0.825e18, "ETH collateral factor 82.5%");
        assertEq(COMPTROLLER.closeFactorMantissa(), 0.5e18, "close factor 50%");
        assertEq(COMPTROLLER.liquidationIncentiveMantissa(), 1.08e18, "liquidation incentive 8%");
    }

    function test_RevertWhen_MintWhilePaused() public {
        vm.prank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, true);

        vm.expectRevert(bytes("mint is paused"));
        borrower.supply(CETH, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                          1. 예치 / 인출
    //////////////////////////////////////////////////////////////*/

    /// @dev 받는 cToken = 예치액 / 환율. cToken 은 8자리라 숫자가 낯설다.
    ///      cETH 환율 ≈ 0.0201 ETH/cETH → 10 ETH 를 넣으면 약 497 cETH.
    function test_Supply_MintsCTokensAtExchangeRate() public {
        uint256 rate = ICToken(CETH).exchangeRateCurrent();
        uint256 minted = borrower.supply(CETH, 10 ether);

        assertApproxEqAbs(minted, 10 ether * 1e18 / rate, 1, "cTokens = amount / rate");
        // cToken 1 단위(1e-8)가 약 2e8 wei 라 그만큼의 내림 오차가 생긴다.
        assertApproxEqAbs(borrower.suppliedOf(CETH), 10 ether, 1e9, "worth 10 ETH");

        console.log("exchange rate (1e28 = 1 ETH per cETH):", rate);
        console.log("cETH minted (8dp):", minted);
    }

    /// @dev 환율 = (현금 + 총대출 - 적립금) / 총발행량
    function test_ExchangeRate_MatchesFormula() public {
        ICToken(CUSDC).accrueInterest();
        ICToken(CETH).accrueInterest();

        assertEq(borrower.computeExchangeRate(CUSDC), ICToken(CUSDC).exchangeRateStored(), "cUSDC");
        assertEq(borrower.computeExchangeRate(CETH), ICToken(CETH).exchangeRateStored(), "cETH");
    }

    function test_Redeem_ReturnsEverything() public {
        uint256 minted = borrower.supply(CETH, 10 ether);
        uint256 received = borrower.redeem(CETH, minted);

        assertApproxEqAbs(received, 10 ether, 1e9, "rounding only");
        assertLe(received, 10 ether, "never more than deposited");
        assertEq(ICToken(CETH).balanceOf(address(borrower)), 0);
    }

    function test_RedeemUnderlying_BurnsMatchingCTokens() public {
        borrower.supply(CETH, 10 ether);
        uint256 ethBefore = address(borrower).balance;

        uint256 burned = borrower.redeemUnderlying(CETH, 4 ether);

        assertEq(address(borrower).balance - ethBefore, 4 ether, "exact underlying");
        assertApproxEqAbs(
            burned,
            4 ether * 1e18 / ICToken(CETH).exchangeRateStored(),
            1,
            "cTokens = amount / rate"
        );
    }

    /*//////////////////////////////////////////////////////////////
                          2. 담보 지정
    //////////////////////////////////////////////////////////////*/

    /// @dev Compound 의 함정: 예치만 해서는 담보가 아니다. enterMarkets 가 필요하다.
    function test_Supply_IsNotCollateralUntilEnterMarkets() public {
        borrower.supply(CETH, 10 ether);

        (uint256 liq0,) = borrower.accountLiquidity();
        assertEq(liq0, 0, "no borrowing power yet");
        assertFalse(borrower.isCollateral(CETH));

        // 옛 cToken 은 revert 대신 에러 코드를 돌려준다 → 래퍼가 CompoundError 로 바꿔 revert
        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        borrower.borrow(CUSDC, _usdc(1_000));

        borrower.enterMarket(CETH);
        (uint256 liq1,) = borrower.accountLiquidity();
        assertTrue(borrower.isCollateral(CETH));
        assertApproxEqRel(liq1, 10 * _price(CETH) * 0.825e18 / 1e18, 1e15, "10 ETH x price x 82.5%");

        borrower.borrow(CUSDC, _usdc(1_000));
        assertEq(_bal(USDC, address(borrower)), _usdc(1_000));

        console.log("borrowing power (USD, 18dp):", liq1);
    }

    function test_RevertWhen_ExitingCollateralThatBacksDebt() public {
        _openPosition(5_000);

        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        borrower.exitMarket(CETH);
    }

    function test_ExitMarket_AllowedWithoutDebt() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrower.exitMarket(CETH);

        assertFalse(borrower.isCollateral(CETH));
    }

    /*//////////////////////////////////////////////////////////////
                          3. 대출 / 상환
    //////////////////////////////////////////////////////////////*/

    function test_Borrow_UsdcAgainstEth() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        (uint256 liqBefore,) = borrower.accountLiquidity();

        borrower.borrow(CUSDC, _usdc(5_000));

        (uint256 liqAfter,) = borrower.accountLiquidity();
        assertEq(_bal(USDC, address(borrower)), _usdc(5_000), "cash in hand");
        assertEq(borrower.debtOf(CUSDC), _usdc(5_000), "debt recorded");
        assertApproxEqRel(
            liqBefore - liqAfter, _usdc(5_000) * _price(CUSDC) / 1e18, 1e12, "limit used"
        );
        assertTrue(borrower.isCollateral(CUSDC), "borrowed market auto-added to assetsIn");
    }

    function test_RevertWhen_BorrowingBeyondCollateralFactor() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        uint256 limit = borrower.maxBorrow(CUSDC);

        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        borrower.borrow(CUSDC, limit * 101 / 100);
    }

    /// @dev Compound 의 이자는 블록 단위다. 시간만 흐르고 블록이 그대로면 이자는 0.
    ///      한 번의 accrue 안에서는 단리: 부채 × (1 + 블록당 이율 × 경과 블록).
    ///      복리는 누군가 accrueInterest 를 부를 때마다 끊어서 쌓인다.
    function test_Interest_AccruesPerBlockNotPerSecond() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrower.borrow(CUSDC, _usdc(5_000));
        uint256 ratePerBlock = ICToken(CUSDC).borrowRatePerBlock();

        vm.warp(block.timestamp + 365 days);
        assertEq(
            ICToken(CUSDC).borrowBalanceCurrent(address(borrower)),
            _usdc(5_000),
            "warp alone: no interest"
        );

        vm.roll(block.number + BLOCKS_PER_YEAR);
        uint256 debt = ICToken(CUSDC).borrowBalanceCurrent(address(borrower));
        uint256 expected = _usdc(5_000) + _usdc(5_000) * ratePerBlock * BLOCKS_PER_YEAR / 1e18;

        assertApproxEqRel(debt, expected, 1e12, "simple interest within one accrual");
        console.log("borrow rate / block :", ratePerBlock);
        console.log("APR (bps)           :", borrower.toAprBps(ratePerBlock));
        console.log("debt after 1y (USDC-wei):", debt);
    }

    function test_Repay_FullDebtIncludingInterest() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrower.borrow(CUSDC, _usdc(5_000));

        vm.roll(block.number + BLOCKS_PER_YEAR);
        uint256 debt = ICToken(CUSDC).borrowBalanceCurrent(address(borrower));
        assertGt(debt, _usdc(5_000), "interest accrued");

        _fund(USDC, address(borrower), _usdc(10_000));
        uint256 repaid = borrower.repay(CUSDC, type(uint256).max);

        assertEq(repaid, debt);
        assertEq(borrower.debtOf(CUSDC), 0);
        assertEq(borrower.healthFactor(), type(uint256).max, "no debt");
    }

    /*//////////////////////////////////////////////////////////////
                          4. 계정 유동성
    //////////////////////////////////////////////////////////////*/

    /// @dev liquidity = Σ(예치가치 × 담보계수) - Σ부채.  예치의 50% 를 빌리면 82.5% - 50% = 32.5% 가 남는다.
    function test_AccountLiquidity_MatchesFormula() public {
        _openPosition(5_000);

        (uint256 liq, uint256 shortfall) = borrower.accountLiquidity();
        (uint256 myLiq, uint256 myShortfall) = borrower.computeAccountLiquidity();
        uint256 supplyValue = borrower.accountData().supplyValue;

        assertApproxEqRel(liq, myLiq, 1e12, "same formula as Comptroller");
        assertEq(shortfall, 0);
        assertEq(myShortfall, 0);
        assertApproxEqRel(liq, supplyValue * 3_250 / 10_000, 1e12, "82.5% - 50%");
        assertApproxEqRel(borrower.healthFactor(), 1.65e18, 1e12, "0.825 / 0.5");
    }

    /// @dev Compound 의 담보계수는 대출 한도이자 청산 기준이다.
    ///      한도까지 빌리면 HF = 1.0 이고, 한 블록 이자만으로 shortfall 이 생겨 청산 대상이 된다.
    ///      (Aave 는 LTV 81% < 청산기준 84% 라서 한도까지 빌려도 HF ≈ 1.04 의 여유가 있다.)
    function test_BorrowLimitIsAlsoTheLiquidationLine() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrower.borrow(CUSDC, borrower.maxBorrow(CUSDC));

        assertApproxEqRel(borrower.healthFactor(), 1e18, 1e12, "HF == 1.0 at the limit");

        vm.roll(block.number + 1);
        ICToken(CUSDC).accrueInterest();

        (uint256 liq, uint256 shortfall) = borrower.accountLiquidity();
        assertEq(liq, 0);
        assertGt(shortfall, 0, "one block of interest -> liquidatable");
        console.log("shortfall after 1 block (USD, 18dp):", shortfall);
    }

    function test_PriceDrop_CreatesShortfall() public {
        _openPosition(7_500);
        (, uint256 shortfall0) = borrower.accountLiquidity();
        assertEq(shortfall0, 0);

        // 75% / 82.5% = 0.909 → ETH 가 약 9.1% 이상 떨어지면 청산 대상
        _mockEthPrice(_price(CETH) * 90 / 100);
        (, uint256 shortfall1) = borrower.accountLiquidity();
        assertGt(shortfall1, 0);
    }

    /*//////////////////////////////////////////////////////////////
                              5. 금리 모델
    //////////////////////////////////////////////////////////////*/

    function test_Rates_MatchJumpRateModel() public view {
        assertEq(
            borrower.computeBorrowRate(CUSDC), ICToken(CUSDC).borrowRatePerBlock(), "cUSDC borrow"
        );
        assertEq(
            borrower.computeBorrowRate(CETH), ICToken(CETH).borrowRatePerBlock(), "cETH borrow"
        );
        assertEq(ICToken(CUSDC).supplyRatePerBlock(), 0, "RF 100% -> no supply rate");
        assertEq(borrower.computeSupplyRate(CUSDC), 0);

        console.log("cUSDC utilization (1e18):", borrower.utilization(CUSDC));
        console.log(
            "cUSDC borrow APR (bps)  :", borrower.toAprBps(ICToken(CUSDC).borrowRatePerBlock())
        );
    }

    /// @dev 이용률을 kink(80%) 위로 밀어 올리면 기울기가 multiplier → jump 로 바뀐다.
    ///      cUSDC: multiplier ≈ 6.25%/년,  jump ≈ 136%/년 (12초 블록, 연 2,628,000 블록 기준)
    function test_Utilization_RateJumpsAboveKink() public {
        IJumpRateModel model = IJumpRateModel(ICToken(CUSDC).interestRateModel());
        uint256 kink = model.kink();
        uint256 rateAtKink = kink * model.multiplierPerBlock() / 1e18 + model.baseRatePerBlock();
        uint256 uBefore = borrower.utilization(CUSDC);
        uint256 rateBefore = ICToken(CUSDC).borrowRatePerBlock();

        // U 를 90% 로: 분모(현금 + 대출 - 적립금)는 빌려도 변하지 않는다 (현금 → 대출로 이동할 뿐).
        ICToken c = ICToken(CUSDC);
        uint256 denom = c.getCash() + c.totalBorrows() - c.totalReserves();
        uint256 toBorrow = denom * 90 / 100 - c.totalBorrows();

        vm.deal(address(borrower), 2_000 ether);
        borrower.supply(CETH, 2_000 ether);
        borrower.enterMarket(CETH);
        borrower.borrow(CUSDC, toBorrow);

        uint256 uAfter = borrower.utilization(CUSDC);
        uint256 rateAfter = c.borrowRatePerBlock();

        assertLt(uBefore, kink, "below kink before");
        assertApproxEqRel(uAfter, 0.9e18, 1e12, "90% after");
        assertEq(rateAfter, borrower.computeBorrowRate(CUSDC), "formula matches");
        assertEq(
            rateAfter - rateAtKink,
            (uAfter - kink) * model.jumpMultiplierPerBlock() / 1e18,
            "jump slope"
        );

        // 10%p 이용률 증가가 금리를 몇 배나 올리는지
        assertGt(rateAfter, rateAtKink * 2, "steep above kink");

        console.log("USDC borrowed to push U:", toBorrow / 1e6);
        console.log("utilization before (bps):", uBefore / 1e14);
        console.log("utilization after  (bps):", uAfter / 1e14);
        console.log("APR before   (bps):", borrower.toAprBps(rateBefore));
        console.log("APR at kink  (bps):", borrower.toAprBps(rateAtKink));
        console.log("APR after    (bps):", borrower.toAprBps(rateAfter));
    }

    /// @dev 메인넷 reserve factor 100%: 대출 이자가 전부 적립금으로 간다.
    ///      총대출과 적립금이 똑같이 늘어 환율이 그대로 → 예치자 수익 0.
    function test_ReserveFactor100_SuppliersEarnNothing() public {
        _fund(USDC, address(borrower), _usdc(100_000));
        borrower.supply(CUSDC, _usdc(100_000));

        ICToken c = ICToken(CUSDC);
        uint256 rate0 = c.exchangeRateStored();
        uint256 borrows0 = c.totalBorrows();
        uint256 reserves0 = c.totalReserves();

        vm.roll(block.number + BLOCKS_PER_YEAR);
        uint256 rate1 = c.exchangeRateCurrent();

        assertEq(rate1, rate0, "exchange rate frozen");
        assertGt(c.totalBorrows(), borrows0, "borrowers still pay");
        assertEq(
            c.totalReserves() - reserves0, c.totalBorrows() - borrows0, "all interest -> reserves"
        );
    }

    /// @dev reserve factor 를 15% 로 낮추면 이자의 85% 가 예치자 몫이 된다.
    ///      supplyRate = borrowRate × (1 - RF) × U
    function test_ReserveFactorLowered_SuppliersEarn() public {
        vm.prank(TIMELOCK);
        assertEq(ICToken(CUSDC)._setReserveFactor(0.15e18), 0);

        ICToken c = ICToken(CUSDC);
        assertApproxEqAbs(
            c.supplyRatePerBlock(), borrower.computeSupplyRate(CUSDC), 1, "supply rate formula"
        );

        _fund(USDC, address(borrower), _usdc(100_000));
        borrower.supply(CUSDC, _usdc(100_000));
        uint256 supplyRate = c.supplyRatePerBlock();
        uint256 rate0 = c.exchangeRateStored();

        vm.roll(block.number + BLOCKS_PER_YEAR);
        uint256 rate1 = c.exchangeRateCurrent();
        uint256 value = c.balanceOfUnderlying(address(borrower));

        assertGt(rate1, rate0, "exchange rate grows");
        assertApproxEqRel(
            value,
            _usdc(100_000) * (1e18 + supplyRate * BLOCKS_PER_YEAR) / 1e18,
            1e14,
            "~supplyRate x blocks"
        );

        console.log("supply APR (bps):", borrower.toAprBps(supplyRate));
        console.log("100k USDC after 1y (USDC-wei):", value);
    }

    /*//////////////////////////////////////////////////////////////
                              6. 레버리지
    //////////////////////////////////////////////////////////////*/

    /// @dev 10 ETH 로 시작해 4바퀴, 매번 남은 한도의 90% 를 빌린다.
    ///      이론상 상한 1 / (1 - 0.825) ≈ 5.71배 보다는 낮아야 한다.
    function test_Leverage_LoopMultipliesExposure() public {
        (uint256 totalEth, uint256 totalUsdc) = borrower.leverageLoop(10 ether, 4, 9_000);

        uint256 lev = borrower.leverage();
        (uint256 liq, uint256 shortfall) = borrower.accountLiquidity();

        assertGt(lev, 2.5e18, "well above 1x");
        assertLt(lev, 5.71e18, "below the 1/(1-CF) ceiling");
        assertGt(liq, 0, "still has room");
        assertEq(shortfall, 0);

        console.log("ETH exposure (wei):", totalEth);
        console.log("USDC borrowed (wei):", totalUsdc);
        console.log("leverage (1e18 = 1x):", lev);
        console.log("health factor      :", borrower.healthFactor());
    }

    /// @dev 레버리지 L 배면 ETH 가 x% 움직일 때 순자산은 L·x% 움직인다.
    function test_Leverage_AmplifiesPriceMoves() public {
        borrower.leverageLoop(10 ether, 4, 9_000);
        uint256 lev = borrower.leverage();
        uint256 equity0 = borrower.equity();
        uint256 price0 = _price(CETH);

        _mockEthPrice(price0 * 110 / 100);
        uint256 gainBps = (borrower.equity() - equity0) * 10_000 / equity0;

        _mockEthPrice(price0 * 90 / 100);
        uint256 lossBps = (equity0 - borrower.equity()) * 10_000 / equity0;

        uint256 expectedBps = 1_000 * lev / 1e18;
        assertApproxEqRel(gainBps, expectedBps, 1e16, "+10% price -> +10%*L equity");
        assertApproxEqRel(lossBps, expectedBps, 1e16, "-10% price -> -10%*L equity");

        console.log("leverage (x100):", lev / 1e16);
        console.log("ETH +10% -> equity (bps):", gainBps);
        console.log("ETH -10% -> equity (bps):", lossBps);
    }

    /*//////////////////////////////////////////////////////////////
                               7. 청산
    //////////////////////////////////////////////////////////////*/

    /// @dev 예치가치의 75% 를 빌린 뒤 ETH 가 12% 떨어지면 한도 = 0.88 × 82.5% = 72.6% < 75%.
    ///      청산자는 부채의 50%(close factor)까지 갚고, 그 가치의 108% 만큼 cETH 를 받는다.
    function test_Liquidation_AfterPriceDrop() public {
        _openPosition(7_500);
        uint256 crashed = _price(CETH) * 88 / 100;
        _mockEthPrice(crashed);

        (, uint256 shortfallBefore) = borrower.accountLiquidity();
        assertGt(shortfallBefore, 0, "liquidatable");

        CompoundV2Actions liquidator = new CompoundV2Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        uint256 debtBefore = ICToken(CUSDC).borrowBalanceCurrent(address(borrower));
        uint256 repay = liquidator.maxRepay(address(borrower), CUSDC);
        (, uint256 expectedSeize) = COMPTROLLER.liquidateCalculateSeizeTokens(CUSDC, CETH, repay);

        uint256 seized = liquidator.liquidate(address(borrower), CUSDC, repay, CETH);

        assertEq(repay, debtBefore / 2, "close factor 50%");
        assertEq(seized, expectedSeize, "seize formula");
        assertEq(borrower.debtOf(CUSDC), debtBefore - repay, "debt reduced");
        (, uint256 shortfallAfter) = borrower.accountLiquidity();
        assertLt(shortfallAfter, shortfallBefore, "position healthier");

        // 청산자의 이익 = 받은 담보 가치 / 갚은 부채 가치 - 1  ≈ 8%
        uint256 seizedEth = seized * ICToken(CETH).exchangeRateStored() / 1e18;
        uint256 collateralValue = seizedEth * crashed / 1e18;
        uint256 debtValue = repay * _price(CUSDC) / 1e18;
        uint256 bonusBps = (collateralValue - debtValue) * 10_000 / debtValue;
        assertApproxEqAbs(bonusBps, 800, 1, "8% liquidation incentive");

        // 받은 것은 cETH. 실제 ETH 가 필요하면 redeem 한다.
        uint256 ethOut = liquidator.redeem(CETH, seized);
        assertApproxEqAbs(ethOut, seizedEth, 1e9);

        console.log("debt repaid   (USDC-wei):", repay);
        console.log("cETH seized   (8dp)     :", seized);
        console.log("ETH redeemed  (wei)     :", ethOut);
        console.log("liquidator bonus (bps)  :", bonusBps);
    }

    function test_RevertWhen_LiquidatingAHealthyPosition() public {
        _openPosition(7_500);

        CompoundV2Actions liquidator = new CompoundV2Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        liquidator.liquidate(address(borrower), CUSDC, _usdc(1_000), CETH);
    }

    function test_RevertWhen_RepayingMoreThanCloseFactor() public {
        _openPosition(7_500);
        _mockEthPrice(_price(CETH) * 88 / 100);

        CompoundV2Actions liquidator = new CompoundV2Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));
        uint256 tooMuch = liquidator.maxRepay(address(borrower), CUSDC) * 2;

        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        liquidator.liquidate(address(borrower), CUSDC, tooMuch, CETH);
    }

    /*//////////////////////////////////////////////////////////////
                     8. 플래시 청산 (자기 자본 0)
    //////////////////////////////////////////////////////////////*/

    /// @dev 가격 조작 없이 실제 상황을 재현한다: 한도까지 빌린 포지션이 이자로 청산 대상이 된다.
    ///      오라클 가격과 Uniswap 가격이 모두 실제 값이라 이익도 현실적이다.
    ///      청산자는 USDC/WETH/ETH 를 한 푼도 갖고 있지 않다.
    function test_FlashLiquidation_ProfitWithZeroCapital() public {
        borrower.supply(CETH, 10 ether);
        borrower.enterMarket(CETH);
        borrower.borrow(CUSDC, borrower.maxBorrow(CUSDC));
        vm.roll(block.number + 1_000);
        ICToken(CUSDC).accrueInterest();
        (, uint256 shortfall) = borrower.accountLiquidity();
        assertGt(shortfall, 0, "interest pushed it under");

        CompoundV2Actions liquidator = new CompoundV2Actions();
        assertEq(_bal(USDC, address(liquidator)), 0);
        assertEq(_bal(WETH, address(liquidator)), 0);
        assertEq(address(liquidator).balance, 0);

        uint256 repay = liquidator.maxRepay(address(borrower), CUSDC);
        uint256 profit = liquidator.flashLiquidate(address(borrower), repay);

        assertGt(profit, 0, "profitable");
        assertEq(_bal(WETH, address(liquidator)), profit, "profit kept as WETH");
        assertEq(_bal(USDC, address(liquidator)), 0, "flash loan fully used");
        assertEq(ICToken(CETH).balanceOf(address(liquidator)), 0, "all seized cETH redeemed");

        // 이익률 = 이익(USD) / 갚은 부채(USD).  8% - 0.3% - 가격 영향 - 오라클·시장가 차이
        uint256 profitUsd = profit * _price(CETH) / 1e18;
        uint256 repayUsd = repay * _price(CUSDC) / 1e18;
        uint256 marginBps = profitUsd * 10_000 / repayUsd;
        assertGt(marginBps, 600, "most of the 8% bonus survives");
        assertLt(marginBps, 800, "but less than the full bonus");

        console.log("flash-borrowed (USDC-wei):", repay);
        console.log("WETH owed to pair (wei)  :", liquidator.lastFlashRepayWeth());
        console.log("profit (WETH-wei)        :", profit);
        console.log("profit (USD, 18dp)       :", profitUsd);
        console.log("margin (bps)             :", marginBps);
    }

    function test_RevertWhen_FlashLiquidatingAHealthyPosition() public {
        _openPosition(5_000);
        CompoundV2Actions liquidator = new CompoundV2Actions();

        vm.expectPartialRevert(CompoundV2Actions.CompoundError.selector);
        liquidator.flashLiquidate(address(borrower), _usdc(1_000));
    }

    function test_RevertWhen_FlashCallbackCalledDirectly() public {
        vm.expectRevert(CompoundV2Actions.NotPair.selector);
        borrower.uniswapV2Call(address(borrower), 1, 0, abi.encode(address(1)));
    }
}
