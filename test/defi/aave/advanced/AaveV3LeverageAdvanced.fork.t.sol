// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AaveV3LeverageAdvanced} from "../../../../src/defi/aave/advanced/AaveV3LeverageAdvanced.sol";
import {DeFiBase, IERC20} from "../../../../src/defi/common/DeFiBase.sol";

/// @notice 1단계: ① 포지션 닫기  ② 정확히 N배  ③ 금리와 순수익률(carry)
///         + 원본 문제(플래시론·루프로 3배)도 같은 계약으로 다시 검증한다.
contract AaveV3LeverageAdvancedTest is Test {
    /*//////////////////////////////////////////////////////////////
                    포크 설정과 도우미 (ForkBase 대신 직접 작성)
    //////////////////////////////////////////////////////////////*/

    uint256 internal constant FORK_BLOCK = 26_375_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant INITIAL = 2 ether;

    AaveV3LeverageAdvanced internal leverager;
    /// @dev 포크 테스트에서는 "개인키를 아무도 모르는 주소" 를 써야 한다.
    ///      vm.addr(1) 이나 makeAddr("user") 는 개인키가 공개되어 있어(1, keccak256("user")),
    ///      메인넷의 그 주소에 EIP-7702 위임 코드(sweeper)가 걸려 있다. 포크에서도 그 코드가
    ///      그대로 살아 있어서 받은 ETH 를 즉시 다른 주소로 빼돌린다.
    ///      해시값을 그대로 주소로 쓰면 대응하는 개인키가 없으므로 아무도 위임을 걸 수 없다.
    address internal user = address(uint160(uint256(keccak256("solidity-learn.advanced.user"))));
    address internal attacker = address(uint160(uint256(keccak256("solidity-learn.advanced.attacker"))));

    /// @dev 고정 블록으로 메인넷을 포크한다. archive 를 지원하는 drpc 가 기본값.
    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        assertEq(user.code.length, 0, "user must be a plain account on mainnet");

        vm.label(user, "user");
        vm.label(attacker, "attacker");
        vm.prank(user);
        leverager = new AaveV3LeverageAdvanced();
        deal(user, INITIAL);
    }

    function _premiumBps() internal view returns (uint256) {
        return leverager.POOL().FLASHLOAN_PREMIUM_TOTAL();
    }

    /// @dev Aave 의 percentMul 과 같은 반올림(반올림 half-up)으로 수수료를 계산한다.
    function _premium(uint256 amount) internal view returns (uint256) {
        return (amount * _premiumBps() + 5_000) / 10_000;
    }

    function _openFlash() internal {
        vm.prank(user);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
    }

    function _openLoop() internal {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
    }

    function _openExact(uint256 n) internal {
        deal(user, INITIAL);
        vm.prank(user);
        leverager.openExactLeverage{value: INITIAL}(n, 1e18);
    }

    function _close() internal returns (uint256 ethBack) {
        vm.prank(user);
        ethBack = leverager.closePosition();
    }

    /*//////////////////////////////////////////////////////////////
                    원본 문제: 3배 만들기
    //////////////////////////////////////////////////////////////*/

    function test_open3xWithFlash() public {
        _openFlash();

        uint256 flashAmount = INITIAL * 2;
        assertApproxEqAbs(leverager.collateralWeth(), INITIAL * 3, 2, "collateral 6 WETH");
        assertApproxEqAbs(leverager.debtWeth(), flashAmount + _premium(flashAmount), 2, "debt 4.002 WETH");
        assertApproxEqRel(leverager.leverage(), 3e18, 2e15, "~3x");
        assertEq(user.balance, 0);
    }

    function test_open3xWithLoop() public {
        _openLoop();

        assertApproxEqAbs(leverager.collateralWeth(), INITIAL * 3, 10, "collateral 6 WETH");
        assertApproxEqAbs(leverager.debtWeth(), INITIAL * 2, 10, "debt 4 WETH");
        assertApproxEqRel(leverager.leverage(), 3e18, 1e14, "exactly 3x");
    }

    /*//////////////////////////////////////////////////////////////
                    ① 포지션 닫기
    //////////////////////////////////////////////////////////////*/

    /// @dev 플래시론으로 열고 플래시론으로 닫으면 수수료를 두 번 낸다.
    ///        열 때: 4 WETH × 0.05% = 0.002
    ///        닫을 때: 부채 4.002 WETH × 0.05% = 0.002001
    ///        돌려받는 ETH = 2 - 0.002 - 0.002001 = 1.995999
    function test_Close_FlashOpenThenClose_PaysTwoPremiums() public {
        _openFlash();
        uint256 debt = leverager.debtWeth();

        uint256 ethBack = _close();

        uint256 openFee = _premium(INITIAL * 2);
        uint256 closeFee = _premium(debt);
        assertApproxEqAbs(ethBack, INITIAL - openFee - closeFee, 10, "2 ETH minus two premiums");
        assertEq(user.balance, ethBack, "ETH delivered to the owner");

        assertEq(leverager.collateralWeth(), 0, "no collateral left");
        assertEq(leverager.debtWeth(), 0, "no debt left");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH stuck");

        console.log("open  fee (wei):", openFee);
        console.log("close fee (wei):", closeFee);
        console.log("ETH back  (wei):", ethBack);
    }

    /// @dev 루프로 열면 수수료가 없으므로, 닫을 때 한 번만 낸다: 2 - 4 × 0.05% = 1.998
    function test_Close_LoopOpenThenClose_PaysOnePremium() public {
        _openLoop();
        uint256 debt = leverager.debtWeth();

        uint256 ethBack = _close();

        assertApproxEqAbs(ethBack, INITIAL - _premium(debt), 20, "2 ETH minus one premium");
        console.log("ETH back (wei):", ethBack);
    }

    /// @dev 1년 뒤 닫으면 그동안의 예치이자와 대출이자 차이가 돌려받는 금액에 반영된다.
    function test_Close_AfterOneYear_ReflectsCarry() public {
        _openLoop();
        uint256 equityBefore = leverager.equityWeth();

        vm.warp(block.timestamp + 365 days);
        uint256 equityAfter = leverager.equityWeth();
        uint256 debt = leverager.debtWeth();

        uint256 ethBack = _close();

        assertApproxEqAbs(ethBack, equityAfter - _premium(debt), 20, "equity after a year minus close fee");
        console.log("equity before (wei):", equityBefore);
        console.log("equity 1y later (wei):", equityAfter);
        console.log("ETH back        (wei):", ethBack);
    }

    function test_Close_WithNoPosition_ReturnsNothing() public {
        assertEq(_close(), 0);
    }

    function test_RevertWhen_NonOwnerCloses() public {
        _openLoop();
        vm.prank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.closePosition();
    }

    /// @dev receive 는 WETH 를 ETH 로 바꿀 때만 받는다.
    function test_RevertWhen_EthSentDirectly() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(leverager).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH transfer rejected");
    }

    /*//////////////////////////////////////////////////////////////
                    ② 정확히 N배
    //////////////////////////////////////////////////////////////*/

    /// @dev 원본 방식(F = 2E)은 3.003배, 공식 F = E(N-1)/(1+Np) 로 빌리면 정확히 3배.
    function test_ExactLeverage_3xIsExactUnlikeOriginal() public {
        _openExact(3e18);

        assertApproxEqRel(leverager.leverage(), 3e18, 1e9, "3x within 1e-9");

        uint256 expectedFlash = leverager.flashAmountFor(INITIAL, 3e18);
        console.log("flash amount, original (wei):", INITIAL * 2);
        console.log("flash amount, exact    (wei):", expectedFlash);
        console.log("leverage (x1e18):", leverager.leverage());
    }

    /// @dev 여러 배수에서 모두 정확해야 한다.
    function test_ExactLeverage_ManyTargets() public {
        uint256[5] memory targets = [uint256(1.5e18), 2e18, 3e18, 4e18, 5e18];

        for (uint256 i = 0; i < targets.length; i++) {
            uint256 snap = vm.snapshotState();
            _openExact(targets[i]);
            assertApproxEqRel(leverager.leverage(), targets[i], 1e9, "exact leverage");
            console.log("target", targets[i] / 1e16, "-> HF", leverager.accountData().healthFactor);
            vm.revertToState(snap);
        }
    }

    /// @dev 최대 배수 = 1 / (1 - 0.81) = 5.263...
    function test_MaxLeverage_IsOneOverOneMinusLtv() public view {
        assertApproxEqRel(leverager.maxLeverage(), 5.263157894736842e18, 1e12);
    }

    function test_RevertWhen_LeverageAboveMaximum() public {
        uint256 maximum = leverager.maxLeverage();
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(AaveV3LeverageAdvanced.LeverageTooHigh.selector, 6e18, maximum));
        leverager.openExactLeverage{value: INITIAL}(6e18, 1e18);
    }

    function test_RevertWhen_LeverageAtOrBelowOne() public {
        vm.prank(user);
        vm.expectRevert(AaveV3LeverageAdvanced.LeverageTooLow.selector);
        leverager.openExactLeverage{value: INITIAL}(1e18, 1e18);
    }

    /*//////////////////////////////////////////////////////////////
                    ③ 금리와 순수익률 (carry)
    //////////////////////////////////////////////////////////////*/

    /// @dev 순수익률 = N·s - (N-1)·b  를 직접 계산해 계약 값과 비교한다.
    function test_NetApr_MatchesFormula() public view {
        (uint256 s, uint256 b) = leverager.rates();

        int256 manual = (int256(3 * s) - int256(2 * b)) * 10_000 / int256(RAY);
        assertEq(leverager.netAprBps(3e18), manual);

        console.log("WETH supply rate (bps):", s * 10_000 / RAY);
        console.log("WETH borrow rate (bps):", b * 10_000 / RAY);
        console.log("net APR 1x (bps):");
        console.logInt(leverager.netAprBps(1e18));
        console.log("net APR 3x (bps):");
        console.logInt(leverager.netAprBps(3e18));
    }

    /// @dev 30일 동안의 순자산 변화가 금리 공식과 맞는지 실제로 시간을 흘려 확인한다.
    ///        Δ순자산 ≈ 담보 × s × t - 부채 × b × t
    function test_Carry_EquityChangeMatchesRates() public {
        _openLoop();
        (uint256 s, uint256 b) = leverager.rates();
        uint256 collateral = leverager.collateralWeth();
        uint256 debt = leverager.debtWeth();
        uint256 equityBefore = leverager.equityWeth();
        uint256 hfBefore = leverager.accountData().healthFactor;

        uint256 t = 30 days;
        vm.warp(block.timestamp + t);

        int256 expected = int256(collateral * s / RAY * t / 365 days) - int256(debt * b / RAY * t / 365 days);
        int256 actual = int256(leverager.equityWeth()) - int256(equityBefore);

        assertApproxEqRel(actual, expected, 2e16, "within 2% (borrow interest compounds)");

        // 대출금리가 더 높으면 부채가 담보보다 빨리 자라 HF 가 떨어진다.
        uint256 hfAfter = leverager.accountData().healthFactor;
        if (b > s) assertLt(hfAfter, hfBefore, "HF erodes when b > s");
        else assertGe(hfAfter, hfBefore);

        console.log("equity change expected (wei):");
        console.logInt(expected);
        console.log("equity change actual   (wei):");
        console.logInt(actual);
    }

    /// @dev 순수익률(N) = s + (N-1)·(s - b).  레버리지는 "예치금리 - 대출금리" 의 차이를 N-1 배로 키운다.
    function test_Carry_LeverageAmplifiesTheSpread() public view {
        (uint256 s, uint256 b) = leverager.rates();
        int256 spread = (int256(s) - int256(b)) * 10_000 / int256(RAY);

        int256 at1 = leverager.netAprBps(1e18);
        int256 at3 = leverager.netAprBps(3e18);
        int256 at5 = leverager.netAprBps(5e18);

        // 각 값을 bps 로 내림하므로 배수(N-1)만큼의 반올림 오차를 허용한다.
        assertApproxEqAbs(at3 - at1, 2 * spread, 2);
        assertApproxEqAbs(at5 - at1, 4 * spread, 4);
    }

    /*//////////////////////////////////////////////////////////////
                    입력 검증 (원본에서 이어받음)
    //////////////////////////////////////////////////////////////*/

    function test_RevertWhen_CallerIsNotOwner() public {
        deal(attacker, INITIAL);
        vm.startPrank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.openExactLeverage{value: INITIAL}(3e18, 1e18);
        vm.stopPrank();
    }

    function test_RevertWhen_ExecuteOperationCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(AaveV3LeverageAdvanced.NotPool.selector);
        leverager.executeOperation(WETH, 1 ether, 0, address(leverager), "");
    }
}
