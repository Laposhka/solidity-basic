// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AaveV3LeverageV2} from "../../../src/defi/aave/AaveV3LeverageV2.sol";
import {DeFiBase, IERC20, Tokens} from "../../../src/defi/common/DeFiBase.sol";
import {IAaveOracle} from "../../../src/defi/interfaces/IAave.sol";

/// @notice 초기자금 2 ETH 로 Aave V3 "ETH 3배 롱" 포지션을 열고 닫는 과정을 검증한다.
///         담보는 WETH, 부채는 USDC.
///         목표: 담보 6 WETH, 부채 = 4 WETH 어치의 USDC, 순자산 ≈ 2 ETH → 3배
///
/// @dev Advanced 버전(담보·부채 모두 WETH)과 다른 점
///      - 열기·닫기에 Uniswap 스왑이 들어가므로 수수료(0.05%)와 가격 차이만큼 오차가 생긴다.
///        그래서 허용 오차가 wei 단위가 아니라 0.1% ~ 1% 단위다.
///      - 부채가 USDC 라 ETH 가격이 내려가면 HF 가 떨어진다. (청산 위험이 가격에 달려 있다)
contract AaveV3LeverageV2Test is Test {
    uint256 internal constant FORK_BLOCK = 26_439_984;

    address internal constant WETH = Tokens.WETH;
    address internal constant USDC = Tokens.USDC;
    IAaveOracle internal constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    uint256 internal constant INITIAL = 2 ether;

    AaveV3LeverageV2 internal leverager;

    /// @dev 포크 테스트에서는 "개인키를 아무도 모르는 주소" 를 써야 한다.
    ///      vm.addr(1) 은 개인키(1)가 공개되어 있어 메인넷의 그 주소에 EIP-7702 위임 코드(sweeper)가 걸려 있고,
    ///      포크에서도 그대로 살아 있어 closePosition 이 보낸 ETH 를 즉시 다른 주소로 빼돌린다.
    ///      해시값을 그대로 주소로 쓰면 대응하는 개인키가 없으므로 아무도 위임을 걸 수 없다.
    address internal user = address(uint160(uint256(keccak256("solidity-learn.v2.user"))));
    address internal attacker = address(uint160(uint256(keccak256("solidity-learn.v2.attacker"))));

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        assertEq(user.code.length, 0, "user must be a plain account on mainnet");

        vm.label(user, "user");
        vm.label(attacker, "attacker");

        // user 가 배포하므로 owner = user. 초기자금 2 ETH 도 user 가 가진다.
        vm.prank(user);
        leverager = new AaveV3LeverageV2();
        deal(user, INITIAL);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _openFlash() internal {
        vm.prank(user);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
    }

    function _openLoop() internal returns (uint256 borrowedUsdc, uint256 collateralWeth) {
        vm.prank(user);
        (borrowedUsdc, collateralWeth) = leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
    }

    /// @dev vm.prank 는 "바로 다음 호출 한 번" 에만 적용된다. 닫기도 반드시 user 로 호출해야 한다.
    function _close() internal returns (uint256 ethBack) {
        vm.prank(user);
        ethBack = leverager.closePosition();
    }

    /// @dev Aave 의 percentMul 과 같은 반올림(half-up)으로 플래시론 수수료를 계산한다.
    function _premium(uint256 amount) internal view returns (uint256) {
        return (amount * leverager.POOL().FLASHLOAN_PREMIUM_TOTAL() + 5_000) / 10_000;
    }

    /// @dev 레버리지 배수 = 담보 / 순자산 (1e18 = 1배). 담보·부채 자산이 달라 USD 가치로 계산한다.
    ///      레버리지 = collateralBase / (collateralBase - debtBase)
    ///      예) 담보 $10,849 · 부채 $7,242 → 10,849 / 3,607 = 3.0076배
    ///      포지션이 없으면(담보 0) 0 을 돌려준다.
    function _leverage() internal view returns (uint256) {
        (,, uint256 collateralBase, uint256 debtBase,) = leverager.position();
        if (collateralBase <= debtBase) return 0;
        return collateralBase * 1e18 / (collateralBase - debtBase);
    }

    /// @dev 현재 레버리지를 계산 과정과 함께 사람이 읽는 형태로 출력한다.
    ///        [label]
    ///          collateralBase (USD): 10849.46
    ///          debtBase       (USD): 7242.11
    ///          leverage = C / (C - D): 3.0076x
    function _logLeverage(string memory label) internal view {
        (,, uint256 collateralBase, uint256 debtBase,) = leverager.position();
        console.log(string.concat("[", label, "]"));
        console.log("  collateralBase (USD):", _fmt(collateralBase, 8, 2));
        console.log("  debtBase       (USD):", _fmt(debtBase, 8, 2));
        console.log("  leverage = C / (C - D):", string.concat(_fmt(_leverage(), 18, 4), "x"));
    }

    /// @dev 고정소수점 정수를 "정수부.소수부" 문자열로 바꾼다.
    ///      value 는 소수 decimals 자리를 가진 값이고, 소수부는 shown 자리까지만 (내림) 보여 준다.
    ///      예) _fmt(3007600070151435420, 18, 4) = "3.0076"
    function _fmt(uint256 value, uint256 decimals, uint256 shown) internal pure returns (string memory) {
        uint256 unit = 10 ** decimals;
        string memory frac = vm.toString(value % unit / 10 ** (decimals - shown));
        while (bytes(frac).length < shown) frac = string.concat("0", frac); // 앞자리 0 채우기 (0.05 → "05")
        return string.concat(vm.toString(value / unit), ".", frac);
    }

    /// @dev 지금 닫으면 돌려받을 WETH 수량 (스왑·플래시론 비용 제외).
    ///      = (담보가치 - 부채가치) 를 오라클 ETH 가격으로 나눈 값.
    function _amountWeth() internal view returns (uint256) {
        (,, uint256 collateralBase, uint256 debtBase,) = leverager.position();
        return (collateralBase - debtBase) * 1e18 / ORACLE.getAssetPrice(WETH);
    }

    /// @dev HF = 담보가치 × 청산기준 / 부채가치.
    ///      WETH/WETH 버전과 달리 가격이 상쇄되지 않으므로 USD 가치(8자리)로 계산한다.
    function _expectedHealthFactor() internal view returns (uint256) {
        AaveV3LeverageV2.AccountData memory d = leverager.accountData();
        return d.totalCollateralBase * d.liquidationThreshold * 1e18 / (d.totalDebtBase * 10_000);
    }

    /// @dev 닫은 뒤에는 Aave 포지션도, 계약 안의 토큰도 남지 않아야 한다.
    function _assertFullyClosed() internal view {
        (uint256 aWethBal, uint256 debtUsdcBal,,,) = leverager.position();
        assertEq(aWethBal, 0, "no collateral left");
        assertEq(debtUsdcBal, 0, "no debt left");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH stuck");
        assertEq(IERC20(USDC).balanceOf(address(leverager)), 0, "no USDC stuck");
        assertEq(address(leverager).balance, 0, "no ETH stuck");
    }

    function _log() internal view {
        (uint256 aWethBal, uint256 debtUsdcBal, uint256 collateralBase, uint256 debtBase, uint256 healthFactor) =
            leverager.position();
        console.log("aWethBal       (wei):", aWethBal);
        console.log("debtUsdcBal    (USDC 6dp):", debtUsdcBal);
        console.log("collateralBase (USD 8dp):", collateralBase);
        console.log("debtBase       (USD 8dp):", debtBase);
        console.log("healthFactor   :", _fmt(healthFactor, 18, 4));
        console.log("leverage = collateralBase / (collateralBase - debtBase):", string.concat(_fmt(_leverage(), 18, 4), "x"));
    }

    /*//////////////////////////////////////////////////////////////
                        1. 플래시론으로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 4 WETH 어치(+ 스왑 수수료분)의 USDC 를 플래시론으로 빌려 WETH 로 바꾼 뒤 담보로 넣고,
    ///      플래시론 원금 + 수수료만큼 USDC 를 Aave 에서 빌려 갚는다.
    ///      → USDC 부채 = 플래시론 금액 + 수수료 (정확히)
    function test_open3xWithFlash() public {
        // 계약이 쓰는 금액을 미리 읽는다. (같은 블록이라 오라클 가격이 같다)
        uint256 flashUsdc = leverager.flashAmountFor(INITIAL);

        _openFlash();

        (uint256 aWethBal, uint256 debtUsdcBal,,, uint256 healthFactor) = leverager.position();

        // 스왑 수수료 0.05% 만큼 6 WETH 보다 조금 적다.
        assertApproxEqRel(aWethBal, INITIAL * 3, 1e15, "collateral ~ 6 WETH (within 0.1%)");
        assertApproxEqAbs(debtUsdcBal, flashUsdc + _premium(flashUsdc), 2, "debt = flash USDC + premium");

        assertApproxEqRel(_leverage(), 3e18, 1e16, "~3x");
        assertGt(healthFactor, 1e18, "safe");

        // 초기자금은 전부 포지션으로 들어갔고, 계약에 남은 토큰은 없다.
        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH left over");
        assertEq(IERC20(USDC).balanceOf(address(leverager)), 0, "no USDC left over");

        _log();
    }

    /*//////////////////////////////////////////////////////////////
                        2. 루프로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev "USDC 빌리기 → WETH 로 바꾸기 → 담보로 넣기" 를 반복한다. 플래시론 수수료는 없다.
    ///      마지막 바퀴에서 0.1% 더 빌리므로 담보는 6 WETH 를 아주 조금 넘는다.
    function test_open3xWithLoop() public {
        (uint256 borrowedUsdc, uint256 collateralWeth) = _openLoop();

        (uint256 aWethBal, uint256 debtUsdcBal,,, uint256 healthFactor) = leverager.position();

        assertGe(aWethBal, INITIAL * 3, "collateral >= 6 WETH");
        assertApproxEqRel(aWethBal, INITIAL * 3, 1e15, "collateral ~ 6 WETH (within 0.1%)");

        // 반환값이 실제 포지션과 일치해야 한다.
        // 부채토큰은 "금액 ÷ 이자지수" 를 반올림해 저장하므로 대출 1번마다 1 wei 정도 차이가 날 수 있다.
        assertEq(collateralWeth, aWethBal, "returned collateral");
        assertApproxEqAbs(borrowedUsdc, debtUsdcBal, 10, "returned borrow = USDC debt");

        assertApproxEqRel(_leverage(), 3e18, 1e16, "~3x");
        assertGt(healthFactor, 1e18, "safe");

        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH left over");
        assertEq(IERC20(USDC).balanceOf(address(leverager)), 0, "no USDC left over");

        _log();
    }

    /// @dev maxLoops 안에 3배에 닿지 못하면 전부 되돌린다. 1바퀴로는 약 3.5 WETH 에 그친다.
    function test_RevertWhen_LoopTooShort() public {
        vm.prank(user);
        vm.expectRevert(AaveV3LeverageV2.LeverageNotReached.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 1);
    }

    /*//////////////////////////////////////////////////////////////
                    3. 건강도(HF)와 ETH 가격
    //////////////////////////////////////////////////////////////*/

    /// @dev Aave 가 계산한 HF 가 "담보가치 × 청산기준 / 부채가치" 와 같아야 한다.
    function test_HealthFactor_MatchesFormula() public {
        _openFlash();
        assertApproxEqRel(leverager.accountData().healthFactor, _expectedHealthFactor(), 1e12);
    }

    /// @dev 부채가 USDC 라 ETH 가격이 x% 내리면 담보가치만 x% 줄어 HF 도 x% 줄어든다.
    ///      HF 가 1 이 되는 가격(청산가격) = 현재가격 / HF.  그 아래로 내려가면 청산 대상이 된다.
    ///      오라클 응답을 vm.mockCall 로 바꿔 가격 하락을 흉내 낸다.
    function test_HealthFactor_DropsWithEthPrice() public {
        _openLoop();
        uint256 price = ORACLE.getAssetPrice(WETH);
        uint256 hfBefore = leverager.accountData().healthFactor;
        (,, uint256 collateralBase, uint256 debtBase,) = leverager.position();
        _logLeverage("ETH price unchanged");

        // ETH -10% → HF -10%
        _mockWethPrice(price * 90 / 100);
        uint256 hfAfter = leverager.accountData().healthFactor;
        assertApproxEqRel(hfAfter, hfBefore * 90 / 100, 1e12, "HF falls with ETH price");

        // 담보가치만 10% 줄고 부채가치는 그대로라 순자산이 더 크게 줄어 레버리지는 올라간다.
        //   C / (C - D)  →  0.9C / (0.9C - D)
        uint256 expectedLeverage = collateralBase * 9 / 10 * 1e18 / (collateralBase * 9 / 10 - debtBase);
        assertApproxEqRel(_leverage(), expectedLeverage, 1e12, "leverage = 0.9C / (0.9C - D)");
        _logLeverage("ETH -10%");

        // 청산가격 바로 아래로 내리면 HF < 1
        uint256 liquidationPrice = price * 1e18 / hfBefore;
        _mockWethPrice(liquidationPrice * 99 / 100);
        assertLt(leverager.accountData().healthFactor, 1e18, "liquidatable below liquidation price");
        _logLeverage("ETH just below liquidation price");

        console.log("ETH price          (USD):", _fmt(price, 8, 2));
        console.log("liquidation price  (USD):", _fmt(liquidationPrice, 8, 2));
    }

    function _mockWethPrice(uint256 price) internal {
        vm.mockCall(address(ORACLE), abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(price));
    }

    /// @dev 최종 HF 가 사용자가 정한 하한보다 낮으면 플래시론 콜백 안에서 되돌리고,
    ///      그 revert 가 Pool 을 거쳐 그대로 올라온다.
    function test_RevertWhen_HealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(AaveV3LeverageV2.NotHealthy.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(2e18);
    }

    /*//////////////////////////////////////////////////////////////
                        4. 포지션 닫기
    //////////////////////////////////////////////////////////////*/

    /// @dev 플래시론(USDC)으로 부채를 갚고, 담보 WETH 를 꺼내 일부를 팔아 플래시론을 갚는다.
    ///      돌려받는 ETH = 순자산 - (열 때·닫을 때의 스왑 수수료, 플래시론 수수료, 오라클·풀 가격 차이)
    function test_Close_FlashOpenThenClose() public {
        _openFlash();
        uint256 amount = _amountWeth();
        _logLeverage("before close");

        uint256 ethBack = _close();

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, amount, 1e16, "ETH back ~ amount (within 1%)");
        assertApproxEqRel(ethBack, INITIAL, 1e16, "ETH back ~ 2 ETH (within 1%)");
        _assertFullyClosed();

        console.log("amount  (wei):", amount);
        console.log("ETH back(wei):", ethBack);
    }

    function test_Close_LoopOpenThenClose() public {
        _openLoop();
        uint256 amount = _amountWeth();
        _logLeverage("before close");

        uint256 ethBack = _close();

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, amount, 1e16, "ETH back ~ amount (within 1%)");
        assertApproxEqRel(ethBack, INITIAL, 1e16, "ETH back ~ 2 ETH (within 1%)");
        _assertFullyClosed();

        console.log("amount  (wei):", amount);
        console.log("ETH back(wei):", ethBack);
    }

    /// @dev 시간이 지나 이자가 붙은 뒤에도 닫기가 깨끗하게 끝나야 한다.
    ///      USDC 부채가 이자만큼 늘었으므로 플래시론 금액도 그만큼 커진다.
    function test_Close_AfterThirtyDays() public {
        _openLoop();
        (, uint256 debtBefore,,,) = leverager.position();
        _logLeverage("right after open");

        vm.warp(block.timestamp + 30 days);
        (, uint256 debtAfter,,,) = leverager.position();
        assertGt(debtAfter, debtBefore, "borrow interest accrued");
        _logLeverage("30 days later");

        uint256 ethBack = _close();
        assertEq(user.balance, ethBack);
        _assertFullyClosed();
    }

    function test_Close_WithNoPosition_ReturnsNothing() public {
        assertEq(_close(), 0);
        _assertFullyClosed();
    }

    /// @dev 소유자가 아니면 닫을 수 없다. (막지 않으면 남이 원하는 시점에 닫고 스왑을 샌드위치할 수 있다)
    function test_RevertWhen_NonOwnerCloses() public {
        _openLoop();
        vm.prank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.closePosition();
    }

    /*//////////////////////////////////////////////////////////////
                        5. 루프로 닫기
    //////////////////////////////////////////////////////////////*/

    function _closeLoop(uint256 maxLoops) internal returns (uint256 ethBack, uint256 loops) {
        vm.prank(user);
        (ethBack, loops) = leverager.closePositionLoop(maxLoops);
    }

    /// @dev 루프로 열고 루프로 닫기. 플래시론을 한 번도 쓰지 않는다.
    ///      3배(HF ≈ 1.26)에서는 3~4바퀴면 부채를 다 갚는다.
    function test_CloseLoop_LoopOpenThenClose() public {
        _openLoop();
        uint256 amount = _amountWeth();
        _logLeverage("before close");

        (uint256 ethBack, uint256 loops) = _closeLoop(10);

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, amount, 1e16, "ETH back ~ amount (within 1%)");
        assertGt(loops, 1, "needs several rounds");
        _assertFullyClosed();

        console.log("loops         :", loops);
        console.log("amount   (wei):", amount);
        console.log("ETH back (wei):", ethBack);
    }

    function test_CloseLoop_FlashOpenThenClose() public {
        _openFlash();
        uint256 amount = _amountWeth();
        _logLeverage("before close");

        (uint256 ethBack,) = _closeLoop(10);

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, amount, 1e16, "ETH back ~ amount (within 1%)");
        _assertFullyClosed();
    }

    /// @dev 같은 포지션을 두 방법으로 닫아 비교한다.
    ///      루프는 플래시론 수수료(부채의 0.05%)를 내지 않으므로 그만큼 더 돌려받는다.
    function test_CloseLoop_ReturnsMoreThanFlashClose() public {
        _openLoop();
        uint256 flashPremiumWeth = _premium(leverager.debtUsdc()) * 1e12 * 1e8 / ORACLE.getAssetPrice(WETH);

        uint256 snap = vm.snapshotState();
        uint256 viaFlash = _close();
        vm.revertToState(snap);
        (uint256 viaLoop,) = _closeLoop(10);

        assertGt(viaLoop, viaFlash, "loop close avoids the flash premium");
        // 차이는 대략 플래시론 수수료. 스왑을 여러 번에 나눠 하므로 가격 영향만큼 조금 다를 수 있다.
        assertApproxEqRel(viaLoop - viaFlash, flashPremiumWeth, 0.2e18, "difference ~ flash premium");

        console.log("ETH back via flash (wei):", viaFlash);
        console.log("ETH back via loop  (wei):", viaLoop);
        console.log("flash premium in ETH    :", flashPremiumWeth);
    }

    /// @dev HF 가 1 에 가까우면 한 바퀴에 꺼낼 수 있는 담보(담보 - 부채/청산기준)가 작아 바퀴 수가 크게 는다.
    ///      ETH 가격을 내려 HF ≈ 1.05 로 만든 뒤 바퀴 수를 비교한다.
    function test_CloseLoop_NeedsMoreLoopsWhenHealthFactorIsLow() public {
        _openLoop();
        _logLeverage("HF 1.26");

        uint256 snap = vm.snapshotState();
        (, uint256 loopsNormal) = _closeLoop(50);
        vm.revertToState(snap);

        uint256 hf = leverager.accountData().healthFactor;
        _mockWethPrice(ORACLE.getAssetPrice(WETH) * 1.05e18 / hf);
        assertApproxEqRel(leverager.accountData().healthFactor, 1.05e18, 1e14, "HF ~ 1.05");
        _logLeverage("HF 1.05");

        (, uint256 loopsLowHf) = _closeLoop(50);
        _assertFullyClosed();

        assertGt(loopsLowHf, loopsNormal, "lower HF -> more rounds");
        console.log("loops at HF 1.26:", loopsNormal);
        console.log("loops at HF 1.05:", loopsLowHf);
    }

    /// @dev HF < 1 (청산 대상)이면 담보를 한 푼도 꺼낼 수 없어 루프로는 닫을 수 없다.
    ///      플래시론은 "먼저 빌려서 갚고, 그다음 담보를 꺼내므로" 같은 상황에서도 닫을 수 있다.
    function test_CloseLoop_FailsWhenLiquidatable_ButFlashCloseWorks() public {
        _openLoop();

        uint256 hf = leverager.accountData().healthFactor;
        _mockWethPrice(ORACLE.getAssetPrice(WETH) * 0.99e18 / hf); // HF ≈ 0.99
        assertLt(leverager.accountData().healthFactor, 1e18, "liquidatable");
        _logLeverage("HF 0.99");

        vm.prank(user);
        vm.expectRevert(AaveV3LeverageV2.NoWithdrawableCollateral.selector);
        leverager.closePositionLoop(10);

        uint256 ethBack = _close();
        assertGt(ethBack, 0, "flash close still returns ETH");
        _assertFullyClosed();
    }

    /// @dev maxLoops 안에 부채를 다 갚지 못하면 전부 되돌린다. 1바퀴로는 부채의 일부만 갚는다.
    function test_RevertWhen_CloseLoopTooFewLoops() public {
        _openLoop();
        vm.prank(user);
        vm.expectRevert(AaveV3LeverageV2.DebtNotRepaid.selector);
        leverager.closePositionLoop(1);
    }

    function test_CloseLoop_WithNoPosition_ReturnsNothing() public {
        (uint256 ethBack, uint256 loops) = _closeLoop(10);
        assertEq(ethBack, 0);
        assertEq(loops, 0);
        _assertFullyClosed();
    }

    function test_RevertWhen_CloseLoopZeroLoops() public {
        _openLoop();
        vm.prank(user);
        vm.expectRevert(AaveV3LeverageV2.ZeroLoops.selector);
        leverager.closePositionLoop(0);
    }

    function test_RevertWhen_NonOwnerClosesLoop() public {
        _openLoop();
        vm.prank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.closePositionLoop(10);
    }

    /*//////////////////////////////////////////////////////////////
                        6. 입력 검증
    //////////////////////////////////////////////////////////////*/

    function test_RevertWhen_CallerIsNotOwner() public {
        deal(attacker, INITIAL);
        vm.startPrank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
        vm.stopPrank();
    }

    function test_RevertWhen_ZeroAmountOrZeroLoops() public {
        vm.startPrank(user);
        vm.expectRevert(AaveV3LeverageV2.ZeroAmount.selector);
        leverager.openLeverageWithFlash(1e18);
        vm.expectRevert(AaveV3LeverageV2.ZeroAmount.selector);
        leverager.openLeverageWithLoop(1e18, 10);
        vm.expectRevert(AaveV3LeverageV2.ZeroLoops.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 0);
        vm.stopPrank();
    }

    /// @dev 콜백은 Pool 만 부를 수 있다.
    function test_RevertWhen_ExecuteOperationCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(AaveV3LeverageV2.NotPool.selector);
        leverager.executeOperation(USDC, 1e6, 0, address(leverager), "");
    }

    /// @dev 남이 시작한 플래시론의 수신자로 우리 계약을 지정해도 콜백이 거부한다.
    function test_RevertWhen_FlashInitiatedByOthers() public {
        vm.prank(address(leverager.POOL()));
        vm.expectRevert(AaveV3LeverageV2.FlashNotActive.selector);
        leverager.executeOperation(USDC, 1e6, 0, attacker, "");
    }

    /// @dev receive 는 WETH 를 ETH 로 바꿀 때만 받는다.
    function test_RevertWhen_EthSentDirectly() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(leverager).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH transfer rejected");
    }
}
