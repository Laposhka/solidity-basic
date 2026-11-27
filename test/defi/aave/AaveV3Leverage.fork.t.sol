// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {AaveV3Leverage} from "../../../src/defi/aave/AaveV3Leverage.sol";
import {DeFiBase, IERC20} from "../../../src/defi/common/DeFiBase.sol";
import {IAaveOracle} from "../../../src/defi/interfaces/IAave.sol";

/// @notice 초기자금 2 ETH 로 Aave V3 WETH 3배 레버리지를 만드는 두 방법을 검증한다.
///         목표: 담보 6 WETH, 부채 4 WETH, 순자산 2 WETH → 3배
contract AaveV3LeverageTest is ForkBase {
    address internal constant ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;

    AaveV3Leverage internal leverager;
    address internal user = vm.addr(1);
    address internal attacker = vm.addr(2);

    uint256 internal constant INITIAL = 2 ether;

    function setUp() public {
        _fork();

        // user 가 배포하므로 owner = user. 초기자금 2 ETH 도 user 가 가진다.
        vm.prank(user);
        leverager = new AaveV3Leverage();
        deal(user, INITIAL);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    /// @dev 레버리지 배수 = 담보 / 순자산 (1e18 = 1배)
    function _leverage() internal view returns (uint256) {
        (,, uint256 collateralBase, uint256 debtBase,) = leverager.position();
        return collateralBase * 1e18 / (collateralBase - debtBase);
    }

    /// @dev HF = 담보 × 청산기준(84%) / 부채. 담보·부채가 같은 WETH 라 가격이 상쇄된다.
    function _expectedHealthFactor(uint256 collateralWeth, uint256 debtWeth) internal pure returns (uint256) {
        return collateralWeth * 8_400 * 1e18 / (debtWeth * 10_000);
    }

    function _log() internal view {
        (uint256 aWethBal, uint256 debtWethBal, uint256 collateralBase, uint256 debtBase, uint256 healthFactor) =
            leverager.position();
        console.log("aWethBal       (wei):", aWethBal);
        console.log("debtWethBal    (wei):", debtWethBal);
        console.log("collateralBase (USD 8dp):", collateralBase);
        console.log("debtBase       (USD 8dp):", debtBase);
        console.log("healthFactor   :", healthFactor);
        console.log("leverage (x1e18):", _leverage());
    }

    /*//////////////////////////////////////////////////////////////
                        1. 플래시론으로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 담보 6 WETH, 부채 = 플래시론 4 WETH + 수수료 0.05% = 4.002 WETH.
    ///      수수료만큼 부채가 많아 레버리지는 정확히 3배가 아니라 약 3.003배가 된다.
    function test_open3xWithFlash() public {
        vm.prank(user);
        leverager.openLeverageWithFlash{value: INITIAL}(1e18);

        (uint256 aWethBal, uint256 debtWethBal,,, uint256 healthFactor) = leverager.position();

        uint256 flashAmount = INITIAL * 2;
        uint256 premium = flashAmount * leverager.POOL().FLASHLOAN_PREMIUM_TOTAL() / 10_000;

        assertApproxEqAbs(aWethBal, INITIAL * 3, 2, "collateral = 6 WETH");
        assertApproxEqAbs(debtWethBal, flashAmount + premium, 2, "debt = 4 WETH + 0.05% premium");
        assertEq(premium, 0.002 ether, "premium 0.002 WETH");

        assertApproxEqRel(_leverage(), 3e18, 2e15, "~3x (premium adds 0.1%)");
        assertApproxEqRel(healthFactor, _expectedHealthFactor(aWethBal, debtWethBal), 1e14, "HF = 6 x 0.84 / 4.002");
        assertGt(healthFactor, 1e18, "safe");

        // 초기자금은 전부 포지션으로 들어갔고, 계약에 남은 WETH 는 없다.
        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH left over");

        _log();
    }

    /*//////////////////////////////////////////////////////////////
                        2. 루프로 3배
    //////////////////////////////////////////////////////////////*/

    /// @dev 플래시론 수수료가 없으므로 담보 6, 부채 4 로 정확히 3배가 된다.
    ///
    ///      오차 허용 10 wei 인 이유: aToken 은 "금액 ÷ 이자지수" 를 내림한 scaled balance 로 저장되어
    ///      예치(supply) 1번마다 최대 1 wei 씩 깎인다. 루프는 예치 5번, 대출 4번을 한다.
    function test_open3xWithLoop() public {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);

        (uint256 aWethBal, uint256 debtWethBal,,, uint256 healthFactor) = leverager.position();

        assertApproxEqAbs(aWethBal, INITIAL * 3, 10, "collateral = 6 WETH");
        assertApproxEqAbs(debtWethBal, INITIAL * 2, 10, "debt = 4 WETH");

        assertApproxEqRel(_leverage(), 3e18, 1e14, "exactly 3x");
        assertApproxEqRel(healthFactor, 1.26e18, 1e14, "HF = 6 x 0.84 / 4 = 1.26");

        assertEq(user.balance, 0, "user spent 2 ETH");
        assertEq(IERC20(WETH).balanceOf(address(leverager)), 0, "no WETH left over");

        _log();
    }

    /// @dev LTV 81% 에서 95% 씩 빌리면 담보는 2 → 3.54 → 4.80 → 5.83 → 6.00 으로 4바퀴 만에 닿는다.
    ///      maxLoops 가 3 이면 5.83 에서 멈추므로 전체가 되돌려진다.
    function test_RevertWhen_MaxLoopsTooFewToReach3x() public {
        vm.prank(user);
        vm.expectRevert(AaveV3Leverage.LeverageNotReached.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 3);
    }

    function test_Loop_ReachesTargetInFourRounds() public {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 4);
        assertApproxEqRel(_leverage(), 3e18, 1e14);
    }

    /*//////////////////////////////////////////////////////////////
                     3. 건강도 하한 (minHealthFactor)
    //////////////////////////////////////////////////////////////*/

    /// @dev 3배 포지션의 HF 는 약 1.26. 하한을 1.3 으로 주면 두 방법 모두 되돌려진다.
    function test_RevertWhen_FlashHealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(AaveV3Leverage.NotHealthy.selector);
        leverager.openLeverageWithFlash{value: INITIAL}(1.3e18);
    }

    function test_RevertWhen_LoopHealthFactorBelowMinimum() public {
        vm.prank(user);
        vm.expectRevert(AaveV3Leverage.NotHealthy.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1.3e18, 10);
    }

    /// @dev 담보와 부채가 모두 WETH 라 ETH 가격이 30% 떨어져도 HF 는 그대로다.
    ///      담보가치와 부채가치가 같은 비율로 줄어들기 때문이다.
    function test_HealthFactorDoesNotDependOnEthPrice() public {
        vm.prank(user);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 10);
        (,, uint256 collBefore, uint256 debtBefore, uint256 hfBefore) = leverager.position();

        uint256 price = IAaveOracle(ORACLE).getAssetPrice(WETH);
        vm.mockCall(ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(price * 70 / 100));

        (,, uint256 collAfter, uint256 debtAfter, uint256 hfAfter) = leverager.position();

        assertApproxEqRel(collAfter, collBefore * 70 / 100, 1e12, "collateral value -30%");
        assertApproxEqRel(debtAfter, debtBefore * 70 / 100, 1e12, "debt value -30%");
        assertApproxEqRel(hfAfter, hfBefore, 1e14, "HF unchanged");
    }

    /*//////////////////////////////////////////////////////////////
                            4. 입력 검증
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
        vm.expectRevert(AaveV3Leverage.ZeroAmount.selector);
        leverager.openLeverageWithFlash(1e18);

        vm.expectRevert(AaveV3Leverage.ZeroAmount.selector);
        leverager.openLeverageWithLoop(1e18, 10);
        vm.stopPrank();
    }

    function test_RevertWhen_ZeroLoops() public {
        vm.prank(user);
        vm.expectRevert(AaveV3Leverage.ZeroLoops.selector);
        leverager.openLeverageWithLoop{value: INITIAL}(1e18, 0);
    }

    /// @dev 플래시론 콜백은 Aave Pool 만 부를 수 있다.
    function test_RevertWhen_ExecuteOperationCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(AaveV3Leverage.NotPool.selector);
        leverager.executeOperation(WETH, 1 ether, 0, address(leverager), abi.encode(uint256(0)));
    }
}
