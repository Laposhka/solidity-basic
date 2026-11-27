// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {CompoundV2LeverageV2} from "../../src/defi/compound/CompoundV2LeverageV2.sol";
import {CompoundV2Actions} from "../../src/defi/compound/CompoundV2Actions.sol";
import {ICToken, IComptroller, ICompoundOracle} from "../../src/defi/interfaces/ICompoundV2.sol";

/// @notice 같은 포지션이 여러 번 연달아 청산되는 경우를 재현한다.
///         희생자: CompoundV2LeverageV2 의 ETH 3배 롱 (담보 cETH, 부채 USDC)
///         청산자: CompoundV2Actions (USDC 로 부채를 대신 갚고 cETH 를 8% 할증해 받는다)
///
/// @dev 왜 연속 청산이 생기나
///      - close factor 50%: 한 번에 부채의 절반까지만 갚을 수 있다. shortfall 이 남아 있으면 바로 다시 청산할 수 있다.
///      - 청산 1번이 HF 를 올리는지 내리는지는 "담보가치 / 부채가치(C/D)" 와 청산 인센티브(1.08)의 비교로 정해진다.
///
///          부채 r 을 갚으면  부채 D → D - r,  담보 C → C - 1.08·r
///          (C - 1.08r) / (D - r)  >  C / D   ⇔   C / D > 1.08
///
///        HF = 0.825 · C / D 이므로 경계는 HF = 0.825 × 1.08 ≈ 0.891
///          HF 0.891 ~ 1.0  → 청산할수록 건강해진다. 몇 번 청산하면 멈춘다.
///          HF < 0.891      → 청산할수록 나빠진다. 담보가 바닥날 때까지 계속 청산되고 부실채권(bad debt)이 남는다.
///
///      실제 사례: 2020-11-26 Compound 의 DAI 오라클 사건.
///        가격 보고처(Coinbase Pro)에서 DAI 가 잠깐 약 $1.30 으로 튀었고, 이를 그대로 받은 Compound 에서
///        DAI 를 빌린 계정들이 대거 청산됐다 (약 8,900만 달러). 부채(DAI) 가치가 갑자기 30% 뛰면
///        아래 test_DeathSpiral 처럼 HF 가 0.891 아래로 떨어진 계정이 생기고, close factor 때문에
///        같은 계정이 여러 번 나뉘어 청산된다. 가격이 원래대로 돌아와도 이미 빼앗긴 담보는 돌아오지 않는다.
contract CompoundV2CascadeLiquidationForkTest is ForkBase {
    IComptroller internal constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    address internal constant CETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address internal constant CUSDC = 0x39AA39c021dfbaE8faC545936693aC917d5E7563;
    address internal constant TIMELOCK = 0x6d903f6003cca6255D85CcA4D3B5E5146dC33925;

    uint256 internal constant INITIAL = 2 ether;
    uint256 internal constant CF = 0.825e18;
    uint256 internal constant INCENTIVE = 1.08e18;

    /// @dev C/D = 1.08 이 되는 HF. 이보다 낮으면 청산이 HF 를 더 떨어뜨린다.
    uint256 internal constant SPIRAL_HF = CF * INCENTIVE / 1e18; // 0.891

    CompoundV2LeverageV2 internal victim;
    CompoundV2Actions internal liquidator;
    address internal oracle;

    address internal victimOwner =
        address(uint160(uint256(keccak256("solidity-learn.cascade.victim"))));

    function setUp() public {
        _fork();
        oracle = COMPTROLLER.oracle();

        vm.startPrank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, false);
        COMPTROLLER._setBorrowPaused(CUSDC, false);
        vm.stopPrank();

        // 희생자: 2 ETH 로 ETH 3배 롱 (HF ≈ 1.238)
        vm.prank(victimOwner);
        victim = new CompoundV2LeverageV2();
        vm.label(address(victim), "victim");
        deal(victimOwner, INITIAL);
        vm.prank(victimOwner);
        victim.openLeverageWithLoop{value: INITIAL}(1e18, 10);

        // 청산자: 이 테스트 계약이 owner. USDC 를 넉넉히 준다.
        liquidator = new CompoundV2Actions();
        vm.label(address(liquidator), "liquidator");
        _fund(USDC, address(liquidator), _usdc(100_000));

        assertEq(COMPTROLLER.liquidationIncentiveMantissa(), INCENTIVE, "incentive 8%");
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _ethPrice() internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(CETH);
    }

    function _usdcPrice() internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(CUSDC);
    }

    /// @dev ETH 가격을 내려 희생자의 HF 를 targetHf 로 만든다. HF 는 ETH 가격에 정비례한다.
    function _dropPriceToHf(uint256 targetHf) internal {
        uint256 newPrice = _ethPrice() * targetHf / victim.accountData().healthFactor;
        vm.mockCall(
            oracle, abi.encodeCall(ICompoundOracle.getUnderlyingPrice, (CETH)), abi.encode(newPrice)
        );
        assertApproxEqRel(victim.accountData().healthFactor, targetHf, 1e12);
    }

    function _hf() internal view returns (uint256) {
        return victim.accountData().healthFactor;
    }

    /// @dev 담보가치 / 부채가치 (1e18 = 1.0). 1.08 보다 작으면 청산이 HF 를 떨어뜨린다.
    function _collateralRatio() internal view returns (uint256) {
        CompoundV2LeverageV2.AccountData memory d = victim.accountData();
        return d.collateralValue * 1e18 / d.debtValue;
    }

    /// @dev 이번에 갚을 수 있는 최대 USDC.
    ///        ① close factor:  부채 × 50%
    ///        ② 담보 한도:     받을 담보(갚은 양 × 1.08)가 남은 담보보다 많으면 cToken 이 거부한다
    ///                         (LIQUIDATE_SEIZE_TOO_MUCH). 반올림 여유로 99.9% 만 쓴다.
    function _maxRepay() internal returns (uint256) {
        uint256 byCloseFactor = liquidator.maxRepay(address(victim), CUSDC);
        uint256 collateralUsdc = victim.collateralEth() * _ethPrice() / _usdcPrice();
        uint256 byCollateral = collateralUsdc * 1e18 / INCENTIVE * 999 / 1000;
        return byCloseFactor < byCollateral ? byCloseFactor : byCollateral;
    }

    function _liquidate(uint256 repay) internal returns (uint256 seizedEth) {
        uint256 seized = liquidator.liquidate(address(victim), CUSDC, repay, CETH);
        seizedEth = seized * ICToken(CETH).exchangeRateStored() / 1e18;
    }

    function _logRound(uint256 round, uint256 repay, uint256 seizedEth) internal view {
        console.log("round", round);
        console.log("  repaid USDC (6dp)  :", repay);
        console.log("  seized ETH  (wei)  :", seizedEth);
        console.log("  victim HF          :", _hf());
        console.log("  victim C/D         :", _collateralRatio());
        console.log("  collateral ETH(wei):", victim.collateralEth());
        console.log("  debt USDC   (6dp)  :", victim.debtUsdc());
    }

    /*//////////////////////////////////////////////////////////////
                1. HF 0.891 ~ 1.0 : 청산이 포지션을 건강하게 만든다
    //////////////////////////////////////////////////////////////*/

    /// @dev HF 0.97 (C/D ≈ 1.18 > 1.08). 최대(부채의 50%)로 한 번 청산하면
    ///        HF = 0.825 × (2·C/D - 1.08) ≈ 1.05
    ///      로 올라가 shortfall 이 사라지고, 두 번째 청산은 Comptroller 가 거부한다 (코드 3, COMPTROLLER_REJECTION).
    ///      부족분은 3% 였는데 부채 절반을 강제로 정리당하고 그 8% 를 벌금으로 낸다 — "과잉 청산".
    function test_OneMaxLiquidation_RestoresHealth_ThenStops() public {
        _dropPriceToHf(0.97e18);
        assertGt(_collateralRatio(), INCENTIVE, "C/D > 1.08");

        uint256 repay = _maxRepay();
        uint256 seizedEth = _liquidate(repay);
        _logRound(1, repay, seizedEth);

        assertGt(_hf(), 1e18, "healthy after one liquidation");
        assertEq(victim.accountData().shortfall, 0, "no shortfall");

        // 더 청산할 수 없다
        vm.expectRevert(abi.encodeWithSelector(CompoundV2Actions.CompoundError.selector, 3));
        liquidator.liquidate(address(victim), CUSDC, _usdc(10), CETH);
    }

    /// @dev 같은 HF 0.97 에서 청산자가 매번 부채의 10% 씩만 갚으면 shortfall 이 조금씩 줄며 여러 번 청산된다.
    ///      (실제로는 여러 청산 봇이 경쟁하며 연달아 조금씩 가져가는 모습)
    ///      갚은 r 마다 shortfall 은 r × (1 - 0.825 × 1.08) = 0.109 r 씩 준다.
    function test_SmallLiquidationsInARow_UntilHealthy() public {
        _dropPriceToHf(0.97e18);

        uint256 rounds;
        uint256 lastHf = _hf();
        while (victim.accountData().shortfall > 0) {
            uint256 repay = victim.debtUsdc() / 10;
            uint256 seizedEth = _liquidate(repay);
            ++rounds;
            _logRound(rounds, repay, seizedEth);

            assertGt(_hf(), lastHf, "each liquidation raises HF (C/D > 1.08)");
            lastHf = _hf();
            assertLt(rounds, 10, "should end quickly");
        }

        assertGt(rounds, 1, "liquidated several times in a row");
        assertGe(_hf(), 1e18, "stops once healthy");
    }

    /*//////////////////////////////////////////////////////////////
            2. HF < 0.891 : 청산할수록 나빠지는 데스 스파이럴
    //////////////////////////////////////////////////////////////*/

    /// @dev HF 0.85 (C/D ≈ 1.03 < 1.08). 청산 1번마다 담보가 부채보다 빨리 줄어 HF 가 계속 떨어진다.
    ///      shortfall 이 사라지지 않으므로 청산자는 담보가 바닥날 때까지 계속 청산할 수 있다.
    ///        D: 1 → 0.5 → 0.25 → 0.125 → ...   (close factor 50%)
    ///        C: 1.03 → 0.49 → 0.22 → 0.085 → ... (매번 갚은 양의 1.08배)
    ///      첫 청산 직후 이미 C/D < 1 (담보 < 부채)이 된다. 5번째 청산은 close factor 가 아니라
    ///      남은 담보에 막혀 담보를 거의 다 가져가고, 처음 부채의 약 4.6% 가 담보 없이 남는다 = 부실채권.
    ///      이 손실은 cUSDC 예치자들이 떠안는다.
    function test_DeathSpiral_LiquidatedUntilCollateralIsGone() public {
        _dropPriceToHf(0.85e18);
        assertLt(_hf(), SPIRAL_HF, "below 0.891");
        assertLt(_collateralRatio(), INCENTIVE, "C/D < 1.08");

        uint256 collateralStart = victim.collateralEth();
        uint256 debtStart = victim.debtUsdc();
        uint256 totalRepaid;
        uint256 totalSeizedEth;

        uint256 rounds;
        uint256 lastHf = _hf();
        // 남은 담보가 0.001 ETH 미만이 될 때까지 (그 아래는 가스비가 더 든다)
        while (victim.collateralEth() > 0.001 ether) {
            uint256 repay = _maxRepay();
            uint256 seizedEth = _liquidate(repay);
            ++rounds;
            totalRepaid += repay;
            totalSeizedEth += seizedEth;
            _logRound(rounds, repay, seizedEth);

            assertLt(_hf(), lastHf, "each liquidation LOWERS HF (C/D < 1.08)");
            lastHf = _hf();
            assertGt(victim.accountData().shortfall, 0, "never becomes healthy");
            assertLt(rounds, 20, "should end");
        }

        uint256 badDebt = victim.debtUsdc();
        CompoundV2LeverageV2.AccountData memory d = victim.accountData();
        assertGt(rounds, 3, "liquidated many times in a row");
        assertLt(victim.collateralEth() * 1000, collateralStart, "collateral almost gone (<0.1%)");
        assertGt(badDebt, debtStart / 50, "debt left (>2% of original)");
        // 담보가 거의 없으니 부족분 ≈ 부채 전체. 누구도 갚을 이유가 없는 빚 = 부실채권.
        assertApproxEqRel(d.shortfall, d.debtValue, 1e15, "shortfall ~ whole debt");

        // 희생자 순자산 2 ETH 는 전부 사라졌다. 청산자는 매번 8% 할증으로 이익을 본다.
        uint256 seizedValueUsdc = totalSeizedEth * _ethPrice() / _usdcPrice();
        assertApproxEqRel(
            seizedValueUsdc, totalRepaid * INCENTIVE / 1e18, 1e15, "liquidator gets 1.08x"
        );

        console.log("rounds               :", rounds);
        console.log("total repaid  (USDC) :", totalRepaid / 1e6);
        console.log("total seized  (ETH wei):", totalSeizedEth);
        console.log("bad debt      (USDC) :", badDebt / 1e6);
    }

    /// @dev 경계 확인: 같은 포지션이라도 HF 가 0.891 위인지 아래인지에 따라 청산 1번의 효과가 반대다.
    function test_SpiralThreshold_IsCollateralFactorTimesIncentive() public {
        uint256 snap = vm.snapshotState();

        _dropPriceToHf(SPIRAL_HF + 0.01e18); // 0.901
        uint256 hfBefore = _hf();
        _liquidate(_maxRepay());
        assertGt(_hf(), hfBefore, "above 0.891: liquidation helps");

        vm.revertToState(snap);

        _dropPriceToHf(SPIRAL_HF - 0.01e18); // 0.881
        hfBefore = _hf();
        _liquidate(_maxRepay());
        assertLt(_hf(), hfBefore, "below 0.891: liquidation hurts");
    }
}
