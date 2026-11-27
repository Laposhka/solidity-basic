// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {CompoundV2LeverageV2} from "../../src/defi/compound/CompoundV2LeverageV2.sol";
import {DeFiBase} from "../../src/defi/common/DeFiBase.sol";
import {FlashAction} from "../../src/defi/common/FlashCallback.sol";
import {ICToken, IComptroller, ICompoundOracle} from "../../src/defi/interfaces/ICompoundV2.sol";
import {IUniswapV2Pair} from "../../src/defi/interfaces/IUniswapV2.sol";

/// @notice 초기자금 2 ETH 로 Compound V2 "ETH 3배 롱" 포지션을 열고 닫는 과정을 검증한다.
///         담보는 ETH(cETH), 부채는 USDC(cUSDC).  (AaveV3LeverageV2.fork.t.sol 과 같은 시나리오)
///
/// @dev 열기·닫기에 Uniswap 이 들어가므로 수수료와 가격 차이만큼 오차가 생긴다.
///      그래서 허용 오차가 wei 단위가 아니라 0.1% ~ 1% 단위다.
contract CompoundV2LeverageV2ForkTest is ForkBase {
    IComptroller internal constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    address internal constant CETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address internal constant CUSDC = 0x39AA39c021dfbaE8faC545936693aC917d5E7563;
    address internal constant TIMELOCK = 0x6d903f6003cca6255D85CcA4D3B5E5146dC33925;
    IUniswapV2Pair internal constant PAIR =
        IUniswapV2Pair(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc);

    uint256 internal constant INITIAL = 2 ether;
    uint256 internal constant CF = 0.825e18;
    uint256 internal constant BLOCKS_PER_DAY = 7_200; // 12초 블록

    /// @dev cETH 는 1e8 자리 토큰이라 예치 1번마다 최대 cToken 1단위(≈ 2e8 wei)씩 내림된다.
    uint256 internal constant MINT_ROUNDING = 1e9;

    CompoundV2LeverageV2 internal leverager;
    address internal oracle;

    /// @dev closePosition 이 ETH 를 보내므로 "개인키를 아무도 모르는 주소" 를 쓴다.
    ///      makeAddr / vm.addr 의 개인키는 공개되어 있어 메인넷에서 EIP-7702 sweeper 가 걸려 있을 수 있다.
    address internal user = address(uint160(uint256(keccak256("solidity-learn.compound-v2.user"))));
    address internal attacker =
        address(uint160(uint256(keccak256("solidity-learn.compound-v2.attacker"))));

    bool internal cUsdcBorrowWasPaused;

    function setUp() public {
        _fork();
        oracle = COMPTROLLER.oracle();
        assertEq(user.code.length, 0, "user must be a plain account on mainnet");

        // 메인넷 V2 는 폐지 단계. cETH 예치와 cUSDC 대출을 거버넌스 권한으로 푼다.
        cUsdcBorrowWasPaused = COMPTROLLER.borrowGuardianPaused(CUSDC);
        vm.startPrank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, false);
        COMPTROLLER._setBorrowPaused(CUSDC, false);
        vm.stopPrank();

        vm.label(user, "user");
        vm.label(attacker, "attacker");

        vm.prank(user);
        leverager = new CompoundV2LeverageV2();
        vm.label(address(leverager), "CompoundV2LeverageV2");
        deal(user, INITIAL);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _openFlash() internal {
        vm.prank(user);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
    }

    function _openLoop() internal returns (uint256 borrowedUsdc, uint256 collateralEth) {
        vm.prank(user);
        (borrowedUsdc, collateralEth) = leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
    }

    function _close() internal returns (uint256 ethBack) {
        vm.prank(user);
        ethBack = leverager.closePosition();
    }

    function _closeLoop(uint256 maxLoops) internal returns (uint256 ethBack, uint256 loops) {
        vm.prank(user);
        (ethBack, loops) = leverager.closePositionLoop(maxLoops);
    }

    function _ethPrice() internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(CETH);
    }

    /// @dev Compound 가 읽는 ETH 가격을 바꾼다. Comptroller 와 우리 계약 모두 이 값을 본다.
    function _mockEthPrice(uint256 price) internal {
        vm.mockCall(
            oracle, abi.encodeCall(ICompoundOracle.getUnderlyingPrice, (CETH)), abi.encode(price)
        );
    }

    /// @dev 레버리지 = 담보가치 / (담보가치 - 부채가치)
    function _leverage() internal view returns (uint256) {
        (,, uint256 collateralValue, uint256 debtValue,) = leverager.position();
        if (collateralValue <= debtValue) return 0;
        return collateralValue * 1e18 / (collateralValue - debtValue);
    }

    /// @dev 지금 닫으면 돌려받을 ETH (비용 제외) = 순자산 / ETH 가격
    function _equityEth() internal view returns (uint256) {
        (,, uint256 collateralValue, uint256 debtValue,) = leverager.position();
        return (collateralValue - debtValue) * 1e18 / _ethPrice();
    }

    function _assertFullyClosed() internal view {
        assertEq(ICToken(CETH).balanceOf(address(leverager)), 0, "no cETH left");
        assertEq(leverager.debtUsdc(), 0, "no debt left");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH stuck");
        assertEq(_bal(USDC, address(leverager)), 0, "no USDC stuck");
        assertEq(address(leverager).balance, 0, "no ETH stuck");
    }

    function _log(string memory label) internal view {
        (
            uint256 suppliedEth,
            uint256 debtUsdcBal,
            uint256 collateralValue,
            uint256 debtValue,
            uint256 hf
        ) = leverager.position();
        console.log(string.concat("[", label, "]"));
        console.log("  suppliedEth     (wei):", suppliedEth);
        console.log("  debtUsdc     (6dp)   :", debtUsdcBal);
        console.log("  collateralValue (USD 18dp):", collateralValue);
        console.log("  debtValue       (USD 18dp):", debtValue);
        console.log("  healthFactor    :", hf);
        console.log("  leverage (x1e18):", _leverage());
    }

    /*//////////////////////////////////////////////////////////////
                        0. 메인넷 상태
    //////////////////////////////////////////////////////////////*/

    function test_Setup_CUsdcBorrowWasPausedOnMainnet() public view {
        assertTrue(cUsdcBorrowWasPaused);
    }

    /*//////////////////////////////////////////////////////////////
                    1. 플래시 스왑으로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 페어에서 4 WETH 를 받아 담보 6 ETH 를 만들고, getAmountIn(4 WETH) 만큼 USDC 를 빌려 갚는다.
    ///      → 담보는 정확히 6 ETH (cToken 반올림 제외), USDC 부채 = 페어에 갚은 USDC
    function test_Open3xWithFlash() public {
        uint256 expectedDebt = leverager.quoteFlashOpenDebt(INITIAL); // 같은 블록이라 준비금이 같다

        _openFlash();

        (uint256 suppliedEth, uint256 debtUsdcBal,,, uint256 hf) = leverager.position();

        assertApproxEqAbs(suppliedEth, INITIAL * 3, MINT_ROUNDING, "collateral = 6 ETH");
        assertEq(debtUsdcBal, expectedDebt, "debt = USDC paid to the pair");

        // 4 WETH 의 오라클 가치보다 V2 수수료(0.3%) + 가격 영향만큼 더 빌렸다.
        uint256 fairUsdc = 4 ether * _ethPrice() / ICompoundOracle(oracle).getUnderlyingPrice(CUSDC);
        assertGt(debtUsdcBal, fairUsdc, "pays V2 fee + price impact");
        assertApproxEqRel(debtUsdcBal, fairUsdc, 1e16, "within 1% of oracle value");

        assertApproxEqRel(_leverage(), 3e18, 1e16, "~3x");
        assertGt(hf, 1e18, "safe");

        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH left over");
        assertEq(_bal(USDC, address(leverager)), 0, "no USDC left over");
        assertEq(address(leverager).balance, 0, "no ETH left over");

        _log("flash open");
        console.log("V2 cost over oracle (bps):", (debtUsdcBal - fairUsdc) * 10_000 / fairUsdc);
    }

    /// @dev V2 페어 가격이 조작돼 있으면(누군가 큰 USDC 로 WETH 를 사 둠) 갚을 USDC 가
    ///      오라클 환산액의 101% 를 넘어 되돌린다. 샌드위치 공격 방어.
    function test_RevertWhen_PairPriceManipulated() public {
        // 공격자가 200만 USDC 로 페어의 WETH 를 사서 WETH 를 비싸게 만든다.
        uint256 usdcIn = 2_000_000e6;
        _fund(USDC, attacker, usdcIn);
        (uint112 r0, uint112 r1,) = PAIR.getReserves();
        uint256 wethOut = usdcIn * 997 * r1 / (uint256(r0) * 1000 + usdcIn * 997);
        vm.startPrank(attacker);
        (bool ok,) =
            USDC.call(abi.encodeWithSignature("transfer(address,uint256)", address(PAIR), usdcIn));
        assertTrue(ok);
        PAIR.swap(0, wethOut, attacker, "");
        vm.stopPrank();

        vm.prank(user);
        vm.expectPartialRevert(CompoundV2LeverageV2.SlippageTooHigh.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
    }

    /*//////////////////////////////////////////////////////////////
                        2. 루프로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev "USDC 빌리기 → V3 에서 WETH 로 → ETH 로 풀어 담보로" 를 반복한다.
    ///      마지막 바퀴에서 0.1% 더 빌리므로 담보는 6 ETH 를 아주 조금 넘는다.
    function test_Open3xWithLoop() public {
        (uint256 borrowedUsdc, uint256 collateralEth) = _openLoop();

        (uint256 suppliedEth, uint256 debtUsdcBal,,, uint256 hf) = leverager.position();

        assertGe(suppliedEth, INITIAL * 3, "collateral >= 6 ETH");
        assertApproxEqRel(suppliedEth, INITIAL * 3, 1e15, "collateral ~ 6 ETH (within 0.1%)");

        // 같은 블록에서 빌린 원금은 이자 없이 그대로 합쳐지므로 반환값과 부채가 정확히 같다.
        assertEq(collateralEth, suppliedEth, "returned collateral");
        assertEq(borrowedUsdc, debtUsdcBal, "returned borrow = USDC debt");

        assertApproxEqRel(_leverage(), 3e18, 1e16, "~3x");
        assertGt(hf, 1e18, "safe");

        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH left over");
        assertEq(_bal(USDC, address(leverager)), 0, "no USDC left over");
        assertEq(address(leverager).balance, 0, "no ETH left over");

        _log("loop open");
    }

    /// @dev 1바퀴로는 2 → 약 3.6 ETH 에 그친다.
    function test_RevertWhen_LoopTooShort() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2LeverageV2.LeverageNotReached.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 1);
    }

    /*//////////////////////////////////////////////////////////////
                    3. 건강도(HF)와 ETH 가격
    //////////////////////////////////////////////////////////////*/

    /// @dev HF = 담보가치 × 담보계수 / 부채가치. 한도는 Comptroller 에서 역산한 값이다.
    function test_HealthFactor_MatchesFormula() public {
        _openFlash();
        CompoundV2LeverageV2.AccountData memory d = leverager.accountData();
        assertApproxEqRel(d.healthFactor, d.collateralValue * CF / d.debtValue, 1e12);
    }

    /// @dev 부채가 USDC 라 ETH 가격이 x% 내리면 HF 도 x% 줄어든다.
    ///      청산가격 = 현재가격 / HF. Compound 는 담보계수가 곧 청산 기준이라 HF 가 곧 "청산까지의 여유" 다.
    function test_HealthFactor_DropsWithEthPrice() public {
        _openLoop();
        uint256 price = _ethPrice();
        uint256 hfBefore = leverager.accountData().healthFactor;
        (,, uint256 collateralValue, uint256 debtValue,) = leverager.position();

        _mockEthPrice(price * 90 / 100);
        assertApproxEqRel(
            leverager.accountData().healthFactor, hfBefore * 90 / 100, 1e12, "ETH -10% -> HF -10%"
        );

        uint256 expectedLeverage =
            collateralValue * 9 / 10 * 1e18 / (collateralValue * 9 / 10 - debtValue);
        assertApproxEqRel(_leverage(), expectedLeverage, 1e12, "leverage = 0.9C / (0.9C - D)");

        uint256 liquidationPrice = price * 1e18 / hfBefore;
        _mockEthPrice(liquidationPrice * 99 / 100);
        CompoundV2LeverageV2.AccountData memory d = leverager.accountData();
        assertLt(d.healthFactor, 1e18, "HF < 1 below liquidation price");
        assertGt(d.shortfall, 0, "shortfall -> liquidatable");

        console.log("ETH price         (USD 18dp):", price);
        console.log("liquidation price (USD 18dp):", liquidationPrice);
    }

    function test_RevertWhen_HealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2LeverageV2.NotHealthy.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(2e18);
    }

    /*//////////////////////////////////////////////////////////////
                        4. 포지션 닫기 (플래시)
    //////////////////////////////////////////////////////////////*/

    /// @dev 페어에서 부채만큼 USDC 를 받아 갚고, 담보를 꺼내 getAmountIn 만큼 WETH 로 갚는다.
    ///      돌려받는 ETH = 순자산 - (열기·닫기의 V2 수수료, 가격 영향, 오라클·풀 가격 차이)
    function test_Close_FlashOpenThenClose() public {
        _openFlash();
        uint256 equity = _equityEth();

        uint256 ethBack = _close();

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, equity, 1e16, "ETH back ~ equity (within 1%)");
        assertApproxEqRel(ethBack, INITIAL, 2e16, "ETH back ~ 2 ETH (within 2%)");
        _assertFullyClosed();

        console.log("equity  (wei):", equity);
        console.log("ETH back(wei):", ethBack);
    }

    function test_Close_LoopOpenThenClose() public {
        _openLoop();
        uint256 equity = _equityEth();

        uint256 ethBack = _close();

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, equity, 1e16, "ETH back ~ equity (within 1%)");
        _assertFullyClosed();
    }

    /// @dev 30일 뒤에도 깨끗하게 닫혀야 한다. Compound 이자는 블록 단위라 vm.roll 로 블록을 넘긴다.
    function test_Close_AfterThirtyDays() public {
        _openLoop();
        uint256 debtBefore = leverager.debtUsdc();

        vm.roll(block.number + 30 * BLOCKS_PER_DAY);
        vm.warp(block.timestamp + 30 days);
        ICToken(CUSDC).accrueInterest();
        assertGt(leverager.debtUsdc(), debtBefore, "borrow interest accrued");

        uint256 ethBack = _close();
        assertEq(user.balance, ethBack);
        _assertFullyClosed();
    }

    function test_Close_WithNoPosition_ReturnsNothing() public {
        assertEq(_close(), 0);
        _assertFullyClosed();
    }

    function test_RevertWhen_NonOwnerCloses() public {
        _openLoop();
        vm.prank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.closePosition();
    }

    /*//////////////////////////////////////////////////////////////
                        5. 루프로 닫기
    //////////////////////////////////////////////////////////////*/

    function test_CloseLoop_LoopOpenThenClose() public {
        _openLoop();
        uint256 equity = _equityEth();

        (uint256 ethBack, uint256 loops) = _closeLoop(10);

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, equity, 1e16, "ETH back ~ equity (within 1%)");
        assertGt(loops, 1, "needs several rounds");
        _assertFullyClosed();

        console.log("loops        :", loops);
        console.log("ETH back(wei):", ethBack);
    }

    function test_CloseLoop_FlashOpenThenClose() public {
        _openFlash();
        uint256 equity = _equityEth();

        (uint256 ethBack,) = _closeLoop(10);

        assertEq(user.balance, ethBack);
        assertApproxEqRel(ethBack, equity, 1e16);
        _assertFullyClosed();
    }

    /// @dev 같은 포지션을 두 방법으로 닫아 비교한다.
    ///      플래시 닫기는 V2(수수료 0.3% + 가격 영향), 루프 닫기는 V3 0.05% 풀에서 스왑하므로 루프가 더 돌려받는다.
    function test_CloseLoop_ReturnsMoreThanFlashClose() public {
        _openLoop();

        uint256 snap = vm.snapshotState();
        uint256 viaFlash = _close();
        vm.revertToState(snap);
        (uint256 viaLoop,) = _closeLoop(10);

        assertGt(viaLoop, viaFlash, "loop close avoids the V2 fee");

        console.log("ETH back via flash (wei):", viaFlash);
        console.log("ETH back via loop  (wei):", viaLoop);
        console.log("difference (bps of debt):", (viaLoop - viaFlash) * 10_000 / (4 ether));
    }

    /// @dev HF 가 1 에 가까우면 한 바퀴에 꺼낼 수 있는 담보(liquidity / 담보계수)가 작아 바퀴 수가 는다.
    function test_CloseLoop_NeedsMoreLoopsWhenHealthFactorIsLow() public {
        _openLoop();

        uint256 snap = vm.snapshotState();
        (, uint256 loopsNormal) = _closeLoop(50);
        vm.revertToState(snap);

        uint256 hf = leverager.accountData().healthFactor;
        _mockEthPrice(_ethPrice() * 1.05e18 / hf);
        assertApproxEqRel(leverager.accountData().healthFactor, 1.05e18, 1e14, "HF ~ 1.05");

        (, uint256 loopsLowHf) = _closeLoop(50);
        _assertFullyClosed();

        assertGt(loopsLowHf, loopsNormal, "lower HF -> more rounds");
        console.log("loops at normal HF:", loopsNormal);
        console.log("loops at HF 1.05  :", loopsLowHf);
    }

    /// @dev shortfall 상태면 담보를 한 푼도 꺼낼 수 없어 루프로는 닫을 수 없다.
    ///      플래시는 "먼저 갚고 나중에 꺼내므로" 같은 상황에서도 닫을 수 있다.
    function test_CloseLoop_FailsWhenLiquidatable_ButFlashCloseWorks() public {
        _openLoop();

        uint256 hf = leverager.accountData().healthFactor;
        _mockEthPrice(_ethPrice() * 0.99e18 / hf); // HF ≈ 0.99
        assertGt(leverager.accountData().shortfall, 0, "liquidatable");

        vm.prank(user);
        vm.expectRevert(CompoundV2LeverageV2.NoWithdrawableCollateral.selector);
        leverager.closePositionLoop(10);

        uint256 ethBack = _close();
        assertGt(ethBack, 0, "flash close still returns ETH");
        _assertFullyClosed();
    }

    function test_RevertWhen_CloseLoopTooFewLoops() public {
        _openLoop();
        vm.prank(user);
        vm.expectRevert(CompoundV2LeverageV2.DebtNotRepaid.selector);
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
        vm.expectRevert(CompoundV2LeverageV2.ZeroLoops.selector);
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
        vm.expectRevert(CompoundV2LeverageV2.ZeroAmount.selector);
        leverager.openLeverageWithFlash(1e18);
        vm.expectRevert(CompoundV2LeverageV2.ZeroAmount.selector);
        leverager.openLeverageWithLoop(1e18, 10);
        vm.expectRevert(CompoundV2LeverageV2.ZeroLoops.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 0);
        vm.stopPrank();
    }

    function test_RevertWhen_CallbackCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(CompoundV2LeverageV2.NotPair.selector);
        leverager.uniswapV2Call(
            address(leverager), 0, 1 ether, abi.encode(FlashAction.OPEN, 0)
        );
    }

    function test_RevertWhen_FlashInitiatedByOthers() public {
        vm.prank(address(PAIR));
        vm.expectRevert(CompoundV2LeverageV2.FlashNotActive.selector);
        leverager.uniswapV2Call(
            attacker, 0, 1 ether, abi.encode(FlashAction.OPEN, 0)
        );
    }

    /// @dev receive 는 WETH 와 cETH 가 보낸 ETH 만 받는다.
    function test_RevertWhen_EthSentDirectly() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(leverager).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH transfer rejected");
    }
}
