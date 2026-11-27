// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {AaveV3Actions} from "../../src/defi/aave/AaveV3Actions.sol";
import {IAaveOracle} from "../../src/defi/interfaces/IAave.sol";

contract AaveV3ActionsForkTest is ForkBase {
    /*//////////////////////////////////////////////////////////////
          주요 자산의 Aave V3 토큰 (DATA.getReserveTokensAddresses 로 확인)
          기초 토큰 WETH·USDC·USDT·DAI·WBTC 는 ForkBase 에 있다.
          V3 메인넷은 stable debt 토큰이 없다 (주소 0).
    //////////////////////////////////////////////////////////////*/

    address internal constant A_ETH_WETH = 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8;
    address internal constant A_ETH_USDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address internal constant A_ETH_USDT = 0x23878914EFE38d27C4D67Ab83ed1b93A74D4086a;
    address internal constant A_ETH_DAI = 0x018008bfb33d285247A21d44E50697654f754e63;
    address internal constant A_ETH_WBTC = 0x5Ee5bf7ae06D1Be5997A1A72006FE6C607eC6DE8;

    address internal constant VARIABLE_DEBT_ETH_WETH = 0xeA51d7853EEFb32b6ee06b1C12E6dcCA88Be0fFE;
    address internal constant VARIABLE_DEBT_ETH_USDC = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;
    address internal constant VARIABLE_DEBT_ETH_USDT = 0x6df1C1E379bC5a00a7b4C6e67A203333772f45A8;
    address internal constant VARIABLE_DEBT_ETH_DAI = 0xcF8d0c70c850859266f5C338b38F9D663181C314;
    address internal constant VARIABLE_DEBT_ETH_WBTC = 0x40aAbEf1aa8f0eEc637E0E7d92fbfFB2F26A8b7B;

    address internal constant ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;

    AaveV3Actions internal borrower;

    function setUp() public {
        _fork();
        borrower = new AaveV3Actions();
        _fund(WETH, address(borrower), _weth(100));
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _price(address asset) internal view returns (uint256) {
        return IAaveOracle(ORACLE).getAssetPrice(asset);
    }

    /// @dev Aave 가 읽는 WETH 가격을 바꾼다. Chainlink 를 직접 조작할 수 없으므로
    ///      오라클의 getAssetPrice(WETH) 호출 결과만 가로챈다.
    function _mockWethPrice(uint256 newPrice) internal {
        vm.mockCall(ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(newPrice));
    }

    /// @dev USD(8자리) → USDC 수량(6자리)
    function _usdcFor(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e6 / _price(USDC);
    }

    /// @dev 담보 10 WETH, 담보가치의 bps 만큼 USDC 를 빌린 포지션.
    function _openPosition(uint256 debtBps) internal returns (uint256 borrowed) {
        borrower.supply(WETH, _weth(10));
        borrowed = _usdcFor(borrower.accountData().totalCollateralBase * debtBps / 10_000);
        borrower.borrow(USDC, borrowed);
    }

    /*//////////////////////////////////////////////////////////////
                          1. 예치 / 인출
    //////////////////////////////////////////////////////////////*/

    /// @dev 예치하면 같은 양의 aToken 이 생기고, 담보가치는 USD(8자리)로 표시된다.
    function test_Supply_MintsATokensAndCountsAsCollateral() public {
        borrower.supply(WETH, _weth(10));

        assertApproxEqAbs(borrower.suppliedOf(WETH), _weth(10), 2, "aToken 1:1");

        AaveV3Actions.AccountData memory d = borrower.accountData();
        assertApproxEqRel(d.totalCollateralBase, 10 * _price(WETH), 1e12, "10 x oracle price");
        assertEq(d.ltv, 8100, "WETH LTV 81%");
        assertEq(d.liquidationThreshold, 8400, "WETH LT 84%");

        console.log("WETH price (USD, 8dp):", _price(WETH));
        console.log("collateral (USD, 8dp):", d.totalCollateralBase);
    }

    function test_Withdraw_ReturnsEverything() public {
        borrower.supply(WETH, _weth(10));
        uint256 got = borrower.withdraw(WETH, type(uint256).max);

        assertApproxEqAbs(got, _weth(10), 2);
        assertEq(borrower.suppliedOf(WETH), 0);
    }

    /// @dev 부채가 있으면 HF 를 1 밑으로 떨어뜨리는 인출은 거부된다.
    function test_RevertWhen_WithdrawWouldBreakHealthFactor() public {
        _openPosition(7_500);
        vm.expectRevert();
        borrower.withdraw(WETH, type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                          2. 대출 / 상환
    //////////////////////////////////////////////////////////////*/

    function test_Borrow_TakesUsdcAndCreatesDebt() public {
        borrower.supply(WETH, _weth(10));
        borrower.borrow(USDC, _usdc(5_000));

        assertEq(_bal(USDC, address(borrower)), _usdc(5_000), "cash in hand");
        assertApproxEqAbs(borrower.debtOf(USDC), _usdc(5_000), 1, "debt token 1:1");
        assertLt(borrower.accountData().availableBorrowsBase, 10 * _price(WETH) * 8100 / 10_000);
    }

    /// @dev 한도 = 담보 × LTV. 그 이상은 빌릴 수 없다.
    function test_RevertWhen_BorrowingBeyondLtv() public {
        borrower.supply(WETH, _weth(10));
        uint256 limit = _usdcFor(borrower.accountData().availableBorrowsBase);

        vm.expectRevert();
        borrower.borrow(USDC, limit * 101 / 100);
    }

    /// @dev 시간이 지나면 이자로 부채가 늘고, type(uint256).max 상환은 이자까지 전부 갚는다.
    function test_Repay_FullDebtIncludingInterest() public {
        borrower.supply(WETH, _weth(10));
        borrower.borrow(USDC, _usdc(5_000));

        vm.warp(block.timestamp + 365 days);
        uint256 debtAfterAYear = borrower.debtOf(USDC);
        assertGt(debtAfterAYear, _usdc(5_000), "interest accrued");

        _fund(USDC, address(borrower), _usdc(10_000));
        uint256 repaid = borrower.repay(USDC, type(uint256).max);

        assertEq(repaid, debtAfterAYear);
        assertEq(borrower.debtOf(USDC), 0);
        assertEq(borrower.healthFactor(), type(uint256).max, "no debt -> infinite HF");

        console.log("borrowed     (USDC):", uint256(5_000));
        console.log("debt after 1y (USDC-wei):", debtAfterAYear);
        console.log("APR approx (bps):", (debtAfterAYear - _usdc(5_000)) * 10_000 / _usdc(5_000));
    }

    /*//////////////////////////////////////////////////////////////
                              3. 건강도
    //////////////////////////////////////////////////////////////*/

    /// @dev HF = 담보 × 청산기준 / 부채.  담보의 75% 를 빌리면 0.84 / 0.75 = 1.12
    function test_HealthFactor_MatchesFormula() public {
        _openPosition(7_500);

        uint256 reported = borrower.healthFactor();
        uint256 computed = borrower.computeHealthFactor();

        assertApproxEqRel(reported, computed, 1e14, "same formula");
        assertApproxEqRel(reported, 1.12e18, 1e15, "0.84 / 0.75");
        console.log("HF reported:", reported);
        console.log("HF computed:", computed);
    }

    function test_HealthFactor_FallsAsDebtGrows() public {
        borrower.supply(WETH, _weth(10));

        borrower.borrow(USDC, _usdc(5_000));
        uint256 hf1 = borrower.healthFactor();
        borrower.borrow(USDC, _usdc(5_000));
        uint256 hf2 = borrower.healthFactor();

        // 부채가 2배 → HF 는 절반
        assertApproxEqRel(hf2 * 2, hf1, 1e14);
        console.log("HF @  5,000 USDC debt:", hf1);
        console.log("HF @ 10,000 USDC debt:", hf2);
    }

    /// @dev 담보 가격이 떨어지면 HF 도 같은 비율로 떨어진다.
    function test_HealthFactor_FallsWithCollateralPrice() public {
        _openPosition(7_500);
        uint256 hfBefore = borrower.healthFactor();

        _mockWethPrice(_price(WETH) * 90 / 100);

        assertApproxEqRel(
            borrower.healthFactor(), hfBefore * 90 / 100, 1e14, "-10% price -> -10% HF"
        );
    }

    /*//////////////////////////////////////////////////////////////
                              4. 이용률
    //////////////////////////////////////////////////////////////*/

    /// @dev 큰 대출이 이용률을 올리고, 금리 모델에 따라 변동금리도 오른다.
    function test_Utilization_BorrowRaisesUtilizationAndRate() public {
        uint256 uBefore = borrower.utilizationBps(USDC);
        (uint256 rateBefore,) = borrower.rates(USDC);

        _fund(WETH, address(borrower), _weth(30_000));
        borrower.supply(WETH, _weth(30_000));
        borrower.borrow(USDC, _usdc(40_000_000));

        uint256 uAfter = borrower.utilizationBps(USDC);
        (uint256 rateAfter,) = borrower.rates(USDC);

        assertGt(uAfter, uBefore, "utilization up");
        assertGt(rateAfter, rateBefore, "borrow rate up");

        console.log("utilization before (bps):", uBefore);
        console.log("utilization after  (bps):", uAfter);
        console.log("variable rate before (bps):", rateBefore / 1e23);
        console.log("variable rate after  (bps):", rateAfter / 1e23);
    }

    /*//////////////////////////////////////////////////////////////
                              5. 레버리지
    //////////////////////////////////////////////////////////////*/

    /// @dev 10 WETH 로 시작해 4바퀴, 매번 한도의 90% 를 빌린다.
    ///      이론상 상한 1 / (1 - 0.81) ≈ 5.26배 보다는 낮아야 한다.
    function test_Leverage_LoopMultipliesExposure() public {
        (uint256 totalWeth, uint256 totalUsdc) = borrower.leverageLoop(_weth(10), 4, 9_000);

        uint256 lev = borrower.leverage();
        assertGt(lev, 2.5e18, "well above 1x");
        assertLt(lev, 5.26e18, "below the 1/(1-LTV) ceiling");
        assertGt(borrower.healthFactor(), 1e18, "still safe");

        console.log("WETH exposure (wei):", totalWeth);
        console.log("USDC borrowed (wei):", totalUsdc);
        console.log("leverage (1e18 = 1x):", lev);
        console.log("health factor      :", borrower.healthFactor());
    }

    /// @dev 레버리지 L 배면 담보 가격이 x% 움직일 때 순자산은 약 L·x% 움직인다.
    ///      부채(USDC)는 가격이 고정이고 담보(WETH)만 움직이기 때문이다.
    ///        Δ순자산 = 0.1·C,  순자산 = C - D  →  비율 = 0.1 · C / (C - D) = 0.1 · L
    function test_Leverage_EffectAmplifiesPriceMoves() public {
        borrower.leverageLoop(_weth(10), 4, 9_000);
        uint256 lev = borrower.leverage();
        uint256 equity0 = borrower.equityBase();
        uint256 price0 = _price(WETH);

        _mockWethPrice(price0 * 110 / 100);
        uint256 equityUp = borrower.equityBase();
        uint256 gainBps = (equityUp - equity0) * 10_000 / equity0;

        _mockWethPrice(price0 * 90 / 100);
        uint256 equityDown = borrower.equityBase();
        uint256 lossBps = (equity0 - equityDown) * 10_000 / equity0;

        uint256 expectedBps = 1_000 * lev / 1e18; // 10% × L
        assertApproxEqRel(gainBps, expectedBps, 1e16, "+10% price -> +10%*L equity");
        assertApproxEqRel(lossBps, expectedBps, 1e16, "-10% price -> -10%*L equity");

        console.log("leverage (x100):", lev / 1e16);
        console.log("WETH +10% -> equity (bps):", gainBps);
        console.log("WETH -10% -> equity (bps):", lossBps);
    }

    /*//////////////////////////////////////////////////////////////
                               6. 청산
    //////////////////////////////////////////////////////////////*/

    /// @dev 담보의 75% 를 빌린 뒤(HF 1.12) WETH 가 12% 떨어지면 HF ≈ 0.986 < 1.
    ///      HF 가 0.95 이상이므로 close factor 50% — 부채의 절반까지만 청산된다.
    ///      청산자는 갚은 부채가치 + 보너스만큼의 WETH 를 받는다.
    function test_Liquidation_AfterPriceDrop() public {
        _openPosition(7_500);
        uint256 debtBefore = borrower.debtOf(USDC);

        uint256 crashed = _price(WETH) * 88 / 100;
        _mockWethPrice(crashed);
        uint256 hfBefore = borrower.healthFactor();
        assertLt(hfBefore, 1e18, "liquidatable");
        assertGt(hfBefore, 0.95e18, "but above 0.95 -> 50% close factor");

        AaveV3Actions liquidator = new AaveV3Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        (uint256 collateralGot, uint256 debtPaid) =
            liquidator.liquidate(WETH, USDC, address(borrower), type(uint256).max);

        assertApproxEqRel(debtPaid, debtBefore / 2, 1e15, "half the debt");
        assertApproxEqRel(borrower.debtOf(USDC), debtBefore / 2, 1e15);
        assertGt(borrower.healthFactor(), hfBefore, "position healthier after");

        // 청산자의 이익 = 받은 WETH 의 가치 / 갚은 USDC 의 가치 - 1
        uint256 collateralValue = collateralGot * crashed / 1e18; // USD 8자리
        uint256 debtValue = debtPaid * _price(USDC) / 1e6; //       USD 8자리
        uint256 bonusBps = (collateralValue - debtValue) * 10_000 / debtValue;
        assertGt(bonusBps, 0, "liquidator profits");
        assertLe(bonusBps, 500, "at most the 5% liquidation bonus");

        console.log("HF before liquidation:", hfBefore);
        console.log("HF after  liquidation:", borrower.healthFactor());
        console.log("debt repaid  (USDC-wei):", debtPaid);
        console.log("WETH seized  (wei)     :", collateralGot);
        console.log("liquidator bonus (bps) :", bonusBps);
    }

    function test_RevertWhen_LiquidatingAHealthyPosition() public {
        _openPosition(7_500);

        AaveV3Actions liquidator = new AaveV3Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        vm.expectRevert();
        liquidator.liquidate(WETH, USDC, address(borrower), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                             7. 플래시론
    //////////////////////////////////////////////////////////////*/

    /// @dev 수수료 0.05%. 1,000,000 USDC → 500 USDC.
    function test_FlashLoan_PremiumIs5Bps() public {
        _fund(USDC, address(borrower), _usdc(1_000)); // 수수료 낼 돈
        uint256 before = _bal(USDC, address(borrower));

        uint256 premium = borrower.flashLoan(USDC, _usdc(1_000_000));

        assertEq(premium, _usdc(500));
        assertEq(before - _bal(USDC, address(borrower)), premium);
        assertEq(borrower.lastFlashBalanceDuring(), before + _usdc(1_000_000));
    }
}
