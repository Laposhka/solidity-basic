// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {CompoundV2Leverage} from "../../src/defi/compound/CompoundV2Leverage.sol";
import {DeFiBase} from "../../src/defi/common/DeFiBase.sol";
import {ICToken, IComptroller, ICompoundOracle} from "../../src/defi/interfaces/ICompoundV2.sol";

/// @notice 초기자금 2 ETH 로 Compound V2 ETH 3배 레버리지를 만드는 두 방법을 검증한다.
///         목표: 담보 6 ETH, 부채 4 ETH, 순자산 2 ETH → 3배
///         (AaveV3Leverage.fork.t.sol 과 같은 시나리오)
contract CompoundV2LeverageForkTest is ForkBase {
    IComptroller internal constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    address internal constant CETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address internal constant TIMELOCK = 0x6d903f6003cca6255D85CcA4D3B5E5146dC33925;

    uint256 internal constant INITIAL = 2 ether;
    uint256 internal constant CF = 0.825e18;
    uint256 internal constant BLOCKS_PER_YEAR = 2_628_000;

    /// @dev cETH 는 1e8 자리 토큰이라 예치 1번마다 최대 cToken 1단위(≈ 환율 2e8 wei)씩 내림된다.
    uint256 internal constant MINT_ROUNDING = 1e9;

    CompoundV2Leverage internal leverager;
    address internal user = makeAddr("user");
    address internal attacker = makeAddr("attacker");
    address internal oracle;

    bool internal cEthMintWasPaused;
    bool internal cEthBorrowWasPaused;

    function setUp() public {
        _fork();
        oracle = COMPTROLLER.oracle();

        // 메인넷 V2 는 폐지 단계라 cETH 의 mint/borrow 가 멈춰 있다. 기록해 두고 거버넌스 권한으로 푼다.
        cEthMintWasPaused = COMPTROLLER.mintGuardianPaused(CETH);
        cEthBorrowWasPaused = COMPTROLLER.borrowGuardianPaused(CETH);
        vm.startPrank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, false);
        COMPTROLLER._setBorrowPaused(CETH, false);
        vm.stopPrank();

        // user 가 배포하므로 owner = user. 초기자금 2 ETH 도 user 가 가진다.
        vm.prank(user);
        leverager = new CompoundV2Leverage();
        vm.label(address(leverager), "CompoundV2Leverage");
        deal(user, INITIAL);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    /// @dev 레버리지 배수 = 담보 / 순자산 (1e18 = 1배)
    function _leverage() internal view returns (uint256) {
        (,, uint256 collateralValue, uint256 debtValue,) = leverager.position();
        return collateralValue * 1e18 / (collateralValue - debtValue);
    }

    /// @dev HF = 담보 × 담보계수(82.5%) / 부채. 담보·부채가 같은 ETH 라 가격이 상쇄된다.
    function _expectedHealthFactor(uint256 collateralEth, uint256 debtEth)
        internal
        pure
        returns (uint256)
    {
        return collateralEth * CF / debtEth;
    }

    function _openWithLoop() internal {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
    }

    function _log() internal view {
        (
            uint256 suppliedEth,
            uint256 debtEth,
            uint256 collateralValue,
            uint256 debtValue,
            uint256 healthFactor
        ) = leverager.position();
        console.log("suppliedEth     (wei):", suppliedEth);
        console.log("debtEth         (wei):", debtEth);
        console.log("collateralValue (USD 18dp):", collateralValue);
        console.log("debtValue       (USD 18dp):", debtValue);
        console.log("healthFactor    :", healthFactor);
        console.log("leverage (x1e18):", _leverage());
    }

    /*//////////////////////////////////////////////////////////////
                            0. 메인넷 상태
    //////////////////////////////////////////////////////////////*/

    function test_Setup_CEthWasPausedOnMainnet() public view {
        assertTrue(cEthMintWasPaused, "mint paused on mainnet");
        assertTrue(cEthBorrowWasPaused, "borrow paused on mainnet");
        (, uint256 cf,) = COMPTROLLER.markets(CETH);
        assertEq(cf, CF, "cETH collateral factor 82.5%");
    }

    /*//////////////////////////////////////////////////////////////
                        1. 플래시 스왑으로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 담보 6 ETH, 부채 = 플래시 4 WETH × 1000/997 + 1 wei ≈ 4.01204 ETH.
    ///      V2 수수료(0.3009%)만큼 부채가 많아 레버리지는 약 3.018배가 된다.
    ///      (Aave 판은 플래시 수수료 0.05% 라 약 3.003배)
    function test_Open3xWithFlash() public {
        vm.prank(user);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);

        (uint256 suppliedEth, uint256 debtEth,,, uint256 healthFactor) = leverager.position();

        uint256 flashAmount = INITIAL * 2;
        uint256 repay = leverager.flashRepayAmount(flashAmount);

        assertApproxEqAbs(suppliedEth, INITIAL * 3, MINT_ROUNDING, "collateral = 6 ETH");
        assertEq(debtEth, repay, "debt = 4 ETH x 1000/997 + 1 wei");
        assertApproxEqAbs(
            repay - flashAmount, 0.012036108324974924 ether, 1, "flash fee ~0.012 ETH (0.3009%)"
        );

        assertApproxEqRel(_leverage(), 3.018e18, 1e15, "~3.018x");
        assertApproxEqRel(
            healthFactor,
            _expectedHealthFactor(suppliedEth, debtEth),
            1e12,
            "HF = 6 x 0.825 / 4.012"
        );
        assertGt(healthFactor, 1e18, "safe");

        // 초기자금은 전부 포지션으로 들어갔고, 계약에 남은 ETH / WETH 는 없다.
        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(address(leverager).balance, 0, "no ETH left over");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH left over");

        _log();
    }

    /*//////////////////////////////////////////////////////////////
                            2. 루프로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 플래시 수수료가 없으므로 담보 6, 부채 4 로 정확히 3배가 된다.
    ///      같은 블록 안에서 빌린 금액은 이자 없이 원금 그대로 합쳐지므로 부채는 wei 단위까지 4 ETH 다.
    function test_Open3xWithLoop() public {
        _openWithLoop();

        (uint256 suppliedEth, uint256 debtEth,,, uint256 healthFactor) = leverager.position();

        assertApproxEqAbs(
            suppliedEth, INITIAL * 3, MINT_ROUNDING * 5, "collateral = 6 ETH (5 mints)"
        );
        assertEq(debtEth, INITIAL * 2, "debt = exactly 4 ETH");

        assertApproxEqRel(_leverage(), 3e18, 1e12, "exactly 3x");
        assertApproxEqRel(healthFactor, 1.2375e18, 1e12, "HF = 6 x 0.825 / 4 = 1.2375");

        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(address(leverager).balance, 0, "no ETH left over");

        _log();
    }

    /// @dev 담보계수 82.5% 에서 95% 씩 빌리면 담보는 2 → 3.57 → 4.87 → 5.96 → 6.00 으로 4바퀴 만에 닿는다.
    ///      maxLoops 가 3 이면 5.96 에서 멈추므로 전체가 되돌려진다.
    function test_RevertWhen_MaxLoopsTooFewToReach3x() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2Leverage.LeverageNotReached.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 3);
    }

    function test_Loop_ReachesTargetInFourRounds() public {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 4);
        assertApproxEqRel(_leverage(), 3e18, 1e12);
    }

    /*//////////////////////////////////////////////////////////////
                     3. 건강도 하한 (minHealthFactor)
    //////////////////////////////////////////////////////////////*/

    /// @dev 3배 포지션의 HF 는 약 1.23. 하한을 1.3 으로 주면 두 방법 모두 되돌려진다.
    function test_RevertWhen_FlashHealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2Leverage.NotHealthy.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(1.3e18);
    }

    function test_RevertWhen_LoopHealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2Leverage.NotHealthy.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1.3e18, 10);
    }

    /// @dev 담보와 부채가 모두 ETH 라 ETH 가격이 30% 떨어져도 HF 는 그대로다.
    ///      담보가치와 부채가치가 같은 비율로 줄어들기 때문이다.
    function test_HealthFactorDoesNotDependOnEthPrice() public {
        _openWithLoop();
        (,, uint256 collBefore, uint256 debtBefore, uint256 hfBefore) = leverager.position();

        uint256 price = ICompoundOracle(oracle).getUnderlyingPrice(CETH);
        vm.mockCall(
            oracle,
            abi.encodeCall(ICompoundOracle.getUnderlyingPrice, (CETH)),
            abi.encode(price * 70 / 100)
        );

        (,, uint256 collAfter, uint256 debtAfter, uint256 hfAfter) = leverager.position();

        assertApproxEqRel(collAfter, collBefore * 70 / 100, 1e12, "collateral value -30%");
        assertApproxEqRel(debtAfter, debtBefore * 70 / 100, 1e12, "debt value -30%");
        assertApproxEqRel(hfAfter, hfBefore, 1e12, "HF unchanged");
    }

    /*//////////////////////////////////////////////////////////////
                    4. 이자 (Compound 판에서 추가)
    //////////////////////////////////////////////////////////////*/

    /// @dev cETH 는 reserve factor 100% 라 예치금리가 0 이다. 1년이 지나면 담보는 그대로, 부채만 늘어 HF 가 떨어진다.
    ///      Compound 는 블록 단위로 이자를 매기므로 vm.warp 가 아니라 vm.roll 로 시간을 보낸다.
    function test_Interest_LowersHealthFactorOverTime() public {
        _openWithLoop();
        (uint256 suppliedBefore, uint256 debtBefore,,, uint256 hfBefore) = leverager.position();
        uint256 ratePerBlock = ICToken(CETH).borrowRatePerBlock();

        vm.roll(block.number + BLOCKS_PER_YEAR);
        ICToken(CETH).accrueInterest();

        (uint256 suppliedAfter, uint256 debtAfter,,, uint256 hfAfter) = leverager.position();

        assertEq(ICToken(CETH).supplyRatePerBlock(), 0, "supply rate 0 (reserve factor 100%)");
        assertEq(suppliedAfter, suppliedBefore, "collateral does not grow");
        // 한 번의 accrue 는 단리: 부채 × (1 + 블록당 이율 × 블록 수)
        assertApproxEqRel(
            debtAfter,
            debtBefore + debtBefore * ratePerBlock * BLOCKS_PER_YEAR / 1e18,
            1e12,
            "debt grows by 1y rate"
        );
        assertLt(hfAfter, hfBefore, "HF falls");

        console.log("borrow APR (bps):", ratePerBlock * BLOCKS_PER_YEAR * 10_000 / 1e18);
        console.log("HF before:", hfBefore);
        console.log("HF after 1 year:", hfAfter);
    }

    /// @dev 가격이 그대로여도 이자만으로 청산 대상이 된다.
    ///      HF 1.2375 → 1.0 이 되려면 부채가 23.75% 늘어야 한다. 약 2.16% 단리로는 11년 남짓.
    function test_Interest_AloneEventuallyCausesShortfall() public {
        _openWithLoop();

        vm.roll(block.number + BLOCKS_PER_YEAR * 10);
        ICToken(CETH).accrueInterest();
        assertEq(leverager.accountData().shortfall, 0, "still safe after 10 years");

        vm.roll(block.number + BLOCKS_PER_YEAR * 2);
        ICToken(CETH).accrueInterest();
        CompoundV2Leverage.AccountData memory d = leverager.accountData();
        assertGt(d.shortfall, 0, "liquidatable after 12 years");
        assertLt(d.healthFactor, 1e18, "HF < 1");
    }

    /*//////////////////////////////////////////////////////////////
                         5. 계정 요약 검증
    //////////////////////////////////////////////////////////////*/

    /// @dev borrowLimit 은 Comptroller 의 liquidity 에서 역산한 값이다. 직접 계산한 담보 × 담보계수와 같아야 한다.
    function test_AccountData_BorrowLimitMatchesCollateralFactor() public {
        _openWithLoop();
        CompoundV2Leverage.AccountData memory d = leverager.accountData();

        assertApproxEqRel(
            d.borrowLimit, d.collateralValue * CF / 1e18, 1e12, "limit = collateral x 82.5%"
        );
        assertEq(d.borrowLimit - d.debtValue, d.liquidity, "liquidity = limit - debt");
        assertEq(d.shortfall, 0);
        assertApproxEqRel(
            leverager.availableBorrowEth(), 6 ether * CF / 1e18 - 4 ether, 1e12, "0.95 ETH more"
        );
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

    function test_RevertWhen_NoEthSent() public {
        vm.startPrank(user);
        vm.expectRevert(CompoundV2Leverage.ZeroAmount.selector);
        leverager.openLeverageWithFlash(1e18);

        vm.expectRevert(CompoundV2Leverage.ZeroAmount.selector);
        leverager.openLeverageWithLoop(1e18, 10);
        vm.stopPrank();
    }

    function test_RevertWhen_ZeroLoops() public {
        vm.prank(user);
        vm.expectRevert(CompoundV2Leverage.ZeroLoops.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 0);
    }

    /// @dev 플래시 콜백은 페어만 부를 수 있다.
    function test_RevertWhen_CallbackCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(CompoundV2Leverage.NotPair.selector);
        leverager.uniswapV2Call(address(leverager), 0, 1 ether, abi.encode(uint256(0)));
    }

    /// @dev 페어를 거치더라도, 남이 시작한 스왑에서 우리를 수신자로 지정하면 막는다.
    function test_RevertWhen_CallbackNotInitiatedByUs() public {
        vm.prank(address(leverager.UNI_V2_PAIR()));
        vm.expectRevert(CompoundV2Leverage.FlashNotActive.selector);
        leverager.uniswapV2Call(attacker, 0, 1 ether, abi.encode(uint256(0)));
    }
}
