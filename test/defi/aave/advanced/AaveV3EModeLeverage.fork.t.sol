/*
forge test --match-path 'test/real/**' --threads 1 \
  --rpc-url https://eth.drpc.org --fork-block-number 26375000 \
  --compute-units-per-second 40 --fork-retries 20 --fork-retry-backoff 3000
*/

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AaveV3EModeLeverage} from "../../../../src/defi/aave/advanced/AaveV3EModeLeverage.sol";
import {AaveV3LeverageAdvanced} from "../../../../src/defi/aave/advanced/AaveV3LeverageAdvanced.sol";
import {IAaveV3PoolEMode} from "../../../../src/defi/aave/advanced/IAaveEMode.sol";

/// @notice 3단계 ⑩ eMode 로 레버리지 한계를 높이고, 그 대가(낮은 HF, 음의 carry)를 확인한다.
contract AaveV3EModeLeverageTest is Test {
    uint256 internal constant FORK_BLOCK = 26_375_000;
    IAaveV3PoolEMode internal constant POOL = IAaveV3PoolEMode(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    uint256 internal constant INITIAL = 2 ether;

    address internal user = _keylessAddress("advanced.emode.user");

    AaveV3EModeLeverage internal lev;

    function _keylessAddress(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        vm.label(user, "user");
        vm.prank(user);
        lev = new AaveV3EModeLeverage();
        deal(user, INITIAL);
    }

    /// @dev vm.prank 는 "바로 다음 외부 호출 한 번" 에만 적용된다.
    ///      lev.enableEMode(lev.ETH_CORRELATED()) 로 쓰면 인자를 구하는 lev.ETH_CORRELATED() 호출이
    ///      prank 를 먼저 써 버려서 enableEMode 는 테스트 계약 주소로 호출되고 NotOwner 가 난다.
    function _enable() internal {
        uint8 category = lev.ETH_CORRELATED();
        vm.prank(user);
        lev.enableEMode(category);
    }

    function _openExact(uint256 n) internal {
        vm.prank(user);
        lev.openExactLeverage{value: INITIAL}(n, 1e18);
    }

    /// @dev 카테고리 1 "ETH correlated": LTV 93%, 청산기준 95%, 보너스 1%.
    function test_EModeCategory_Parameters() public view {
        IAaveV3PoolEMode.CollateralConfig memory c = POOL.getEModeCategoryCollateralConfig(1);
        assertEq(c.ltv, 9_300);
        assertEq(c.liquidationThreshold, 9_500);
        assertEq(c.liquidationBonus, 10_100, "only 1% bonus");
        console.log("label:", POOL.getEModeCategoryLabel(1));
    }

    /// @dev 최대 배수: 일반 1/(1-0.81) = 5.26배  →  eMode 1/(1-0.93) = 14.29배
    function test_EMode_RaisesMaxLeverage() public {
        uint256 normal = lev.maxLeverage();
        _enable();
        uint256 boosted = lev.maxLeverage();

        assertEq(lev.eModeCategory(), 1);
        assertApproxEqRel(normal, 5.263157894736842e18, 1e12);
        assertApproxEqRel(boosted, 14.285714285714285e18, 1e12);

        console.log("max leverage, normal (x1e18):", normal);
        console.log("max leverage, eMode  (x1e18):", boosted);
    }

    /// @dev eMode 없이는 10배가 불가능하다.
    function test_WithoutEMode_10xReverts() public {
        uint256 maximum = lev.maxLeverage();
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(AaveV3LeverageAdvanced.LeverageTooHigh.selector, 10e18, maximum));
        lev.openExactLeverage{value: INITIAL}(10e18, 1e18);
    }

    /// @dev eMode 에서 정확히 10배. HF = 0.95 × 10 / 9 ≈ 1.056 — 일반 모드 3배(1.26)보다 훨씬 1 에 가깝다.
    function test_EMode_Opens10xExactly() public {
        _enable();
        _openExact(10e18);

        assertApproxEqRel(lev.leverage(), 10e18, 1e9, "exactly 10x");
        // 담보 = E + F,  F = E·(N-1)/(1+N·p) = 2 × 9 / 1.005 ≈ 17.91  →  담보 ≈ 19.91 (20 이 아님)
        //  수수료만큼 순자산도 줄어(1.991) 그 10배가 담보가 된다.
        uint256 expectedCollateral = INITIAL + lev.flashAmountFor(INITIAL, 10e18);
        assertApproxEqAbs(lev.collateralWeth(), expectedCollateral, 10, "E + F");
        assertApproxEqRel(lev.accountData().healthFactor, 1.0556e18, 1e3 * 1e12, "HF ~1.056");
        assertEq(lev.accountData().liquidationThreshold, 9_500, "account uses eMode LT");

        console.log("collateral (wei):", lev.collateralWeth());
        console.log("debt       (wei):", lev.debtWeth());
        console.log("HF             :", lev.accountData().healthFactor);
    }

    /// @dev 대출금리 > 예치금리이면 순수익률이 레버리지에 비례해 나빠진다.
    ///      10배에서는 1년 만에 순자산이 눈에 띄게 줄고 HF 도 1 쪽으로 내려간다.
    function test_EMode_HighLeverageMagnifiesNegativeCarry() public {
        (uint256 s, uint256 b) = lev.rates();
        console.log("supply rate (bps):", s * 10_000 / 1e27);
        console.log("borrow rate (bps):", b * 10_000 / 1e27);
        console.log("net APR at  3x (bps):");
        console.logInt(lev.netAprBps(3e18));
        console.log("net APR at 10x (bps):");
        console.logInt(lev.netAprBps(10e18));

        _enable();
        _openExact(10e18);
        uint256 equity0 = lev.equityWeth();
        uint256 hf0 = lev.accountData().healthFactor;

        vm.warp(block.timestamp + 365 days);

        if (b > s) {
            assertLt(lev.netAprBps(10e18), lev.netAprBps(3e18), "worse at higher leverage");
            assertLt(lev.equityWeth(), equity0, "equity shrinks");
            assertLt(lev.accountData().healthFactor, hf0, "HF drifts toward 1");
        }

        console.log("equity now   (wei):", lev.equityWeth());
        console.log("equity 1y ago(wei):", equity0);
        console.log("HF now :", lev.accountData().healthFactor);
        console.log("HF then:", hf0);
    }

    /// @dev eMode 에서도 닫기는 그대로 동작한다 (1단계 기능 상속).
    function test_EMode_CloseReturnsEquity() public {
        _enable();
        _openExact(10e18);
        uint256 equity = lev.equityWeth();
        uint256 debt = lev.debtWeth();

        vm.prank(user);
        uint256 back = lev.closePosition();

        assertApproxEqAbs(back, equity - (debt * 5 + 5_000) / 10_000, 50, "equity minus close premium");
        console.log("ETH back (wei):", back);
    }

    function test_RevertWhen_NonOwnerEnablesEMode() public {
        vm.prank(_keylessAddress("advanced.emode.stranger"));
        vm.expectRevert();
        lev.enableEMode(1);
    }
}
