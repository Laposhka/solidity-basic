// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {AaveV2Actions} from "../../src/defi/aave/AaveV2Actions.sol";
import {
    IAaveOracle,
    IAaveV2DataProvider,
    IAaveV2Configurator
} from "../../src/defi/interfaces/IAave.sol";

contract AaveV2ActionsForkTest is ForkBase {
    /*//////////////////////////////////////////////////////////////
          주요 자산의 Aave V2 토큰 (DATA.getReserveTokensAddresses 로 확인)
          기초 토큰 WETH·USDC·USDT·DAI·WBTC 는 ForkBase 에 있다.
          V2 의 stable debt 토큰은 고정금리 대출이 막혀 쓰지 않으므로 생략한다.
    //////////////////////////////////////////////////////////////*/

    address internal constant A_WETH = 0x030bA81f1c18d280636F32af80b9AAd02Cf0854e;
    address internal constant A_USDC = 0xBcca60bB61934080951369a648Fb03DF4F96263C;
    address internal constant A_USDT = 0x3Ed3B47Dd13EC9a98b44e6204A523E766B225811;
    address internal constant A_DAI = 0x028171bCA77440897B824Ca71D1c56caC55b68A3;
    address internal constant A_WBTC = 0x9ff58f4fFB29fA2266Ab25e75e2A8b3503311656;

    address internal constant VARIABLE_DEBT_WETH = 0xF63B34710400CAd3e044cFfDcAb00a0f32E33eCf;
    address internal constant VARIABLE_DEBT_USDC = 0x619beb58998eD2278e08620f97007e1116D5D25b;
    address internal constant VARIABLE_DEBT_USDT = 0x531842cEbbdD378f8ee36D171d6cC9C4fcf475Ec;
    address internal constant VARIABLE_DEBT_DAI = 0x6C3c78838c761c6Ac7bE9F59fe808ea2A6E4379d;
    address internal constant VARIABLE_DEBT_WBTC = 0x9c39809Dec7F95F5e0713634a4D0701329B3b4d2;

    address internal constant ORACLE = 0xA50ba011c48153De246E5192C8f9258A2ba79Ca9;
    IAaveV2DataProvider internal constant DATA =
        IAaveV2DataProvider(0x057835Ad21a177dbdd3090bB1CAE03EaCF78Fc6d);

    /// @dev V2 설정 변경 권한자(거버넌스 실행자)와 설정 계약.
    address internal constant POOL_ADMIN = 0x5300A1a15135EA4dc7aD5a167152C01EFc9b192A;
    IAaveV2Configurator internal constant CONFIGURATOR =
        IAaveV2Configurator(0x311Bb771e4F8952E6Da169b425E7e92d6Ac45756);

    AaveV2Actions internal borrower;

    bool internal wethWasFrozen;
    bool internal usdcWasFrozen;
    bool internal usdcBorrowingWasEnabled;

    function setUp() public {
        _fork();

        // 메인넷 V2 는 폐지 단계라 동결되어 있다. 실제 상태를 기록해 두고,
        // 거버넌스 권한으로 동결을 풀어 폐지 이전의 V2 동작을 재현한다.
        (,,,,,,,,, wethWasFrozen) = DATA.getReserveConfigurationData(WETH);
        (,,,,,, usdcBorrowingWasEnabled,,, usdcWasFrozen) = DATA.getReserveConfigurationData(USDC);

        vm.startPrank(POOL_ADMIN);
        CONFIGURATOR.unfreezeReserve(WETH);
        CONFIGURATOR.unfreezeReserve(USDC);
        CONFIGURATOR.enableBorrowingOnReserve(USDC, false);
        vm.stopPrank();

        borrower = new AaveV2Actions();
        _fund(WETH, address(borrower), _weth(100));
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _price(address asset) internal view returns (uint256) {
        return IAaveOracle(ORACLE).getAssetPrice(asset);
    }

    /// @dev V2 에서 WETH 가격은 항상 1 ETH 이므로 "ETH 가 떨어진다" 를 표현하려면
    ///      USDC 의 ETH 표시 가격을 올려야 한다.  ETH 가 x 배가 되면 USDC 가격은 1/x 배.
    function _mockEthMove(uint256 numerator, uint256 denominator) internal {
        uint256 newUsdcPrice = _price(USDC) * denominator / numerator;
        vm.mockCall(
            ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (USDC)), abi.encode(newUsdcPrice)
        );
    }

    /// @dev ETH(wei) → USDC 수량
    function _usdcFor(uint256 amountEth) internal view returns (uint256) {
        return amountEth * 1e6 / _price(USDC);
    }

    function _openPosition(uint256 debtBps) internal returns (uint256 borrowed) {
        borrower.deposit(WETH, _weth(10));
        borrowed = _usdcFor(borrower.accountData().totalCollateralETH * debtBps / 10_000);
        borrower.borrow(USDC, borrowed);
    }

    /// @dev 순자산을 USDC 로 환산 (V2 는 ETH 로 주므로 USD 비교를 위해 바꾼다).
    function _equityInUsdc() internal view returns (uint256) {
        return borrower.equityETH() * 1e6 / _price(USDC);
    }

    /*//////////////////////////////////////////////////////////////
                         V2 의 특징: 상태와 단위
    //////////////////////////////////////////////////////////////*/

    function test_Setup_ReservesWereFrozenOnMainnet() public view {
        assertTrue(wethWasFrozen, "WETH frozen on mainnet");
        assertTrue(usdcWasFrozen, "USDC frozen on mainnet");
        assertFalse(usdcBorrowingWasEnabled, "USDC borrowing disabled on mainnet");
    }

    /// @dev V2 오라클은 ETH 단위. WETH = 1e18, USDC = "1 USDC 가 몇 wei 인가".
    function test_Prices_AreQuotedInEth() public view {
        assertEq(_price(WETH), 1e18, "WETH is always 1 ETH");

        uint256 usdPerEth = 1e18 / _price(USDC);
        assertGt(usdPerEth, 2_000);
        assertLt(usdPerEth, 2_300);
        console.log("USDC price (wei per 1 USDC):", _price(USDC));
        console.log("implied ETH price (USD)    :", usdPerEth);
    }

    /*//////////////////////////////////////////////////////////////
                          예치 / 인출
    //////////////////////////////////////////////////////////////*/

    function test_Deposit_MintsATokens() public {
        borrower.deposit(WETH, _weth(10));

        assertApproxEqAbs(borrower.suppliedOf(WETH), _weth(10), 2);
        // WETH 는 1 ETH 이므로 담보가치(ETH) = 수량 그대로.
        assertApproxEqAbs(borrower.accountData().totalCollateralETH, _weth(10), 2);
        assertEq(borrower.accountData().ltv, 8250, "WETH LTV 82.5%");
    }

    function test_Withdraw_ReturnsEverything() public {
        borrower.deposit(WETH, _weth(10));
        uint256 got = borrower.withdraw(WETH, type(uint256).max);

        assertApproxEqAbs(got, _weth(10), 2);
        assertEq(borrower.suppliedOf(WETH), 0);
    }

    /*//////////////////////////////////////////////////////////////
                          대출 / 상환
    //////////////////////////////////////////////////////////////*/

    function test_Borrow_CreatesDebt() public {
        borrower.deposit(WETH, _weth(10));
        borrower.borrow(USDC, _usdc(5_000));

        assertEq(_bal(USDC, address(borrower)), _usdc(5_000));
        assertApproxEqAbs(borrower.debtOf(USDC), _usdc(5_000), 1);
    }

    function test_Repay_FullDebtIncludingInterest() public {
        borrower.deposit(WETH, _weth(10));
        borrower.borrow(USDC, _usdc(5_000));

        vm.warp(block.timestamp + 365 days);
        uint256 debt = borrower.debtOf(USDC);
        assertGt(debt, _usdc(5_000), "interest accrued");

        _fund(USDC, address(borrower), _usdc(10_000));
        borrower.repay(USDC, type(uint256).max);

        assertEq(borrower.debtOf(USDC), 0);
        console.log("debt after 1y (USDC-wei):", debt);
        console.log("APR approx (bps):", (debt - _usdc(5_000)) * 10_000 / _usdc(5_000));
    }

    /*//////////////////////////////////////////////////////////////
                              건강도
    //////////////////////////////////////////////////////////////*/

    /// @dev WETH 청산기준 86%. 75% 를 빌리면 0.86 / 0.75 ≈ 1.1467
    function test_HealthFactor_MatchesFormula() public {
        _openPosition(7_500);

        uint256 reported = borrower.healthFactor();
        assertApproxEqRel(reported, borrower.computeHealthFactor(), 1e14);
        assertApproxEqRel(reported, 1.146666e18, 1e15, "0.86 / 0.75");
        console.log("HF:", reported);
    }

    /*//////////////////////////////////////////////////////////////
                              이용률
    //////////////////////////////////////////////////////////////*/

    /// @dev U = 총부채 / (가용유동성 + 총부채)
    function test_Utilization_FormulaAndRateRise() public {
        (uint256 available, uint256 stableDebt, uint256 variableDebt,,,,,,,) =
            DATA.getReserveData(USDC);
        uint256 manual =
            (stableDebt + variableDebt) * 10_000 / (available + stableDebt + variableDebt);
        assertEq(borrower.utilizationBps(USDC), manual);

        uint256 uBefore = borrower.utilizationBps(USDC);
        (uint256 rateBefore,) = borrower.rates(USDC);

        _fund(WETH, address(borrower), _weth(4_000));
        borrower.deposit(WETH, _weth(4_000));
        borrower.borrow(USDC, _usdc(5_000_000));

        uint256 uAfter = borrower.utilizationBps(USDC);
        (uint256 rateAfter,) = borrower.rates(USDC);

        assertGt(uAfter, uBefore);
        assertGt(rateAfter, rateBefore);

        console.log("utilization before (bps):", uBefore);
        console.log("utilization after  (bps):", uAfter);
        console.log("variable rate before (bps):", rateBefore / 1e23);
        console.log("variable rate after  (bps):", rateAfter / 1e23);
    }

    /*//////////////////////////////////////////////////////////////
                              레버리지
    //////////////////////////////////////////////////////////////*/

    function test_Leverage_LoopMultipliesExposure() public {
        (uint256 totalWeth,) = borrower.leverageLoop(_weth(10), 4, 9_000);

        uint256 lev = borrower.leverage();
        assertGt(lev, 2.5e18);
        assertLt(lev, 5.72e18, "below 1/(1-0.825)");
        assertGt(borrower.healthFactor(), 1e18);

        console.log("WETH exposure (wei):", totalWeth);
        console.log("leverage (x100):", lev / 1e16);
    }

    /// @dev V2 는 ETH 단위라 레버리지 효과를 USD 로 보려면 환산이 필요하다.
    ///      ETH 가 10% 오르면 USDC 의 ETH 가격은 1/1.1 배가 된다.
    function test_Leverage_EffectAmplifiesPriceMoves() public {
        borrower.leverageLoop(_weth(10), 4, 9_000);
        uint256 lev = borrower.leverage();
        uint256 equity0 = _equityInUsdc();

        _mockEthMove(110, 100);
        uint256 gainBps = (_equityInUsdc() - equity0) * 10_000 / equity0;

        assertApproxEqRel(gainBps, 1_000 * lev / 1e18, 1e16, "+10% ETH -> +10%*L equity");
        console.log("leverage (x100):", lev / 1e16);
        console.log("ETH +10% -> equity in USD (bps):", gainBps);
    }

    /*//////////////////////////////////////////////////////////////
                               청산
    //////////////////////////////////////////////////////////////*/

    /// @dev ETH 15% 하락 → HF = 0.86 × 0.85 / 0.75 ≈ 0.975.
    ///
    ///      원래 V2 사양은 close factor 50% 고정이지만, 포크 블록의 메인넷 V2 는 폐지 과정에서
    ///      동작이 바뀌어 부채 전액을 한 번에 청산한다. 같은 HF 에서 V3 는 50% 만 청산했다.
    function test_Liquidation_AfterEthPriceDrop() public {
        _openPosition(7_500);
        uint256 debtBefore = borrower.debtOf(USDC);

        _mockEthMove(85, 100);
        uint256 hfBefore = borrower.healthFactor();
        assertLt(hfBefore, 1e18, "liquidatable");
        assertGt(hfBefore, 0.95e18, "same HF band where V3 caps at 50%");

        AaveV2Actions liquidator = new AaveV2Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        (uint256 wethGot, uint256 usdcPaid) =
            liquidator.liquidate(WETH, USDC, address(borrower), type(uint256).max);

        assertApproxEqRel(usdcPaid, debtBefore, 1e15, "mainnet V2 now allows a 100% close factor");
        assertLe(borrower.debtOf(USDC), 1, "debt cleared");

        // 받은 WETH(=ETH) 가치 대비 갚은 USDC 의 ETH 가치
        uint256 debtValueEth = usdcPaid * _price(USDC) / 1e6;
        uint256 bonusBps = (wethGot - debtValueEth) * 10_000 / debtValueEth;
        assertGt(bonusBps, 0, "liquidator profits");
        assertLe(bonusBps, 500, "at most the 5% bonus");

        console.log("HF before        :", hfBefore);
        console.log("debt before (wei):", debtBefore);
        console.log("USDC repaid (wei):", usdcPaid);
        console.log("WETH seized (wei):", wethGot);
        console.log("bonus (bps)      :", bonusBps);
    }

    function test_RevertWhen_LiquidatingAHealthyPosition() public {
        _openPosition(7_500);

        AaveV2Actions liquidator = new AaveV2Actions();
        _fund(USDC, address(liquidator), _usdc(100_000));

        vm.expectRevert();
        liquidator.liquidate(WETH, USDC, address(borrower), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                              7. 플래시론
    //////////////////////////////////////////////////////////////*/

    function _one(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
    }

    function _one(uint256 v) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](1);
        arr[0] = v;
    }

    function _available(address asset) internal view returns (uint256 available) {
        (available,,,,,,,,,) = DATA.getReserveData(asset);
    }

    /// @dev 100만 USDC 를 빌렸다 갚는다. 수수료 0.09% = 900 USDC 는 계약이 미리 갖고 있어야 한다.
    ///      수수료는 Pool 에 남아 aUSDC 예치자들의 몫이 된다 → 가용유동성이 수수료만큼 늘어난다.
    function test_FlashLoan_RepaysWithPremium() public {
        uint256 amount = _usdc(1_000_000);
        uint256 premium = borrower.flashFee(amount);
        assertEq(premium, _usdc(900), "0.09% fee");

        _fund(USDC, address(borrower), premium);
        uint256 availableBefore = _available(USDC);

        borrower.flashLoan(_one(USDC), _one(amount), _one(0));

        assertEq(
            borrower.lastFlashBalanceDuring(USDC),
            amount + premium,
            "had amount + own premium during callback"
        );
        assertEq(borrower.lastFlashPremium(USDC), premium);
        assertEq(_bal(USDC, address(borrower)), 0, "paid the premium");
        assertEq(borrower.debtOf(USDC), 0, "mode 0 leaves no debt");
        assertEq(
            _available(USDC), availableBefore + premium, "premium stays in the pool for depositors"
        );
    }

    /// @dev V2 flashLoan 은 여러 자산을 한 번에 빌린다. 콜백은 한 번만 불린다.
    function test_FlashLoan_MultipleAssetsAtOnce() public {
        address[] memory assets = new address[](3);
        (assets[0], assets[1], assets[2]) = (WETH, USDC, DAI);
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (_weth(1_000), _usdc(500_000), 500_000e18);
        uint256[] memory modes = new uint256[](3); // 모두 0

        // 수수료만 미리 넣어 둔다. (borrower 는 setUp 에서 WETH 100 개를 이미 갖고 있다)
        _fund(USDC, address(borrower), borrower.flashFee(amounts[1]));
        _fund(DAI, address(borrower), borrower.flashFee(amounts[2]));
        uint256 wethBefore = _bal(WETH, address(borrower));

        borrower.flashLoan(assets, amounts, modes);

        assertEq(borrower.lastFlashBalanceDuring(WETH), wethBefore + amounts[0], "WETH received");
        assertEq(
            borrower.lastFlashBalanceDuring(USDC),
            amounts[1] + borrower.flashFee(amounts[1]),
            "USDC received"
        );
        assertEq(
            borrower.lastFlashBalanceDuring(DAI),
            amounts[2] + borrower.flashFee(amounts[2]),
            "DAI received"
        );
        assertEq(
            _bal(WETH, address(borrower)),
            wethBefore - borrower.flashFee(amounts[0]),
            "WETH fee paid"
        );
        assertEq(_bal(USDC, address(borrower)), 0, "USDC fee paid");
        assertEq(_bal(DAI, address(borrower)), 0, "DAI fee paid");
    }

    /// @dev 수수료를 낼 토큰이 없으면 Pool 의 transferFrom 이 실패해 전체가 되돌려진다.
    function test_RevertWhen_FlashLoanCannotPayPremium() public {
        assertEq(_bal(USDC, address(borrower)), 0);
        vm.expectRevert();
        borrower.flashLoan(_one(USDC), _one(_usdc(1_000_000)), _one(0));
    }

    /// @dev mode 2: 갚지 않고 변동금리 부채로 남긴다. 수수료는 걷히지 않는다.
    ///      결과는 "borrow" 와 같지만, 콜백 안에서 받은 돈을 먼저 쓸 수 있다는 점이 다르다.
    ///      (예: 받은 USDC 로 WETH 를 사서 담보로 넣으면, 그 담보 덕분에 부채 검사를 통과한다)
    function test_FlashLoan_Mode2_OpensDebtInsteadOfRepaying() public {
        borrower.deposit(WETH, _weth(10));
        uint256 amount = _usdc(5_000);

        borrower.flashLoan(_one(USDC), _one(amount), _one(2));

        assertEq(_bal(USDC, address(borrower)), amount, "keeps the full amount");
        assertApproxEqAbs(borrower.debtOf(USDC), amount, 1, "variable debt = amount, no premium");
        assertGt(borrower.lastFlashPremium(USDC), 0, "premium is computed ...");
        assertLt(borrower.healthFactor(), type(uint256).max, "... but a debt was opened instead");
    }

    /// @dev mode 2 는 대출이므로 담보 검사를 받는다. 담보가 없으면 VL_COLLATERAL_BALANCE_IS_0 ("9").
    function test_RevertWhen_FlashMode2WithoutCollateral() public {
        vm.expectRevert(bytes("9"));
        borrower.flashLoan(_one(USDC), _one(_usdc(5_000)), _one(2));
    }

    /// @dev V2 의 플래시론 검사(validateFlashloan)는 배열 길이만 본다. 동결된 자산도 mode 0 으로 빌릴 수 있다.
    ///      반면 예치는 VL_RESERVE_FROZEN ("3") 으로 막힌다.
    function test_FlashLoan_WorksEvenOnFrozenReserve() public {
        vm.prank(POOL_ADMIN);
        CONFIGURATOR.freezeReserve(WETH);

        vm.expectRevert(bytes("3"));
        borrower.deposit(WETH, _weth(1));

        borrower.flashLoan(_one(WETH), _one(_weth(100)), _one(0));
        assertEq(borrower.lastFlashBalanceDuring(WETH), _weth(200), "flash loan still works");
    }

    function test_RevertWhen_FlashCallbackCalledDirectly() public {
        vm.expectRevert(AaveV2Actions.NotPool.selector);
        borrower.executeOperation(
            _one(USDC), _one(1), _one(0), address(borrower), abi.encode(_one(0))
        );
    }

    /// @dev 남이 시작한 플래시론에서 우리를 수신자로 지정해도 거부한다.
    function test_RevertWhen_FlashInitiatedByOthers() public {
        vm.prank(address(borrower.POOL()));
        vm.expectRevert(AaveV2Actions.FlashNotActive.selector);
        borrower.executeOperation(
            _one(USDC), _one(1), _one(0), address(0xBEEF), abi.encode(_one(0))
        );
    }
}
