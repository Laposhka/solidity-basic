// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {UniswapV3Actions} from "../../src/defi/uniswap/UniswapV3Actions.sol";
import {IAaveOracle} from "../../src/defi/interfaces/IAave.sol";

contract UniswapV3ActionsForkTest is ForkBase {
    /*//////////////////////////////////////////////////////////////
          주요 V3 풀 (Factory.getPool 로 확인). 이름 끝 숫자는 수수료 (bps × 100)
          기초 토큰 WETH·USDC·USDT·DAI·WBTC 는 ForkBase 에 있다.
    //////////////////////////////////////////////////////////////*/

    address internal constant POOL_USDC_WETH_500 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant POOL_USDC_WETH_3000 = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;
    address internal constant POOL_WETH_USDT_500 = 0x11b815efB8f581194ae79006d24E0d814B7697F6;
    address internal constant POOL_DAI_WETH_500 = 0x60594a405d53811d3BC4766596EFD80fd545A270;
    address internal constant POOL_DAI_WETH_3000 = 0xC2e9F25Be6257c210d7Adf0D4Cd6E3E881ba25f8;
    address internal constant POOL_WBTC_WETH_500 = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address internal constant POOL_WBTC_WETH_3000 = 0xCBCdF9626bC03E24f779434178A73a0B4bad62eD;
    address internal constant POOL_USDC_USDT_100 = 0x3416cF6C708Da44DB2624D63ea0AAef7113527C6;
    address internal constant POOL_DAI_USDC_100 = 0x5777d92f208679DB4b9778590Fa3CAB3aC9e2168;

    UniswapV3Actions internal v3;

    int24 internal constant SPACING = 10; // 0.05% 풀의 tickSpacing

    function setUp() public {
        _fork();
        v3 = new UniswapV3Actions();
        _fund(USDC, address(v3), _usdc(2_000_000));
        _fund(WETH, address(v3), _weth(1_000));
    }

    /// @dev 현재 tick 을 포함하는 좁은 구간 [아래 1칸, 위 2칸].
    function _narrowRange() internal view returns (int24 lower, int24 upper) {
        int24 tick = v3.spotTick();
        int24 base = (tick / SPACING) * SPACING;
        lower = base - SPACING;
        upper = base + 2 * SPACING;
    }

    /*//////////////////////////////////////////////////////////////
                              1. 스왑
    //////////////////////////////////////////////////////////////*/

    /// @dev 출력 ≈ 입력 / 가격 × (1 - 0.05%). 깊은 풀이라 가격 영향은 아주 작다.
    function test_Swap_ExactInputSingle() public {
        uint256 amountIn = _usdc(10_000);
        uint256 price = v3.spotUsdcPerWeth();
        uint256 ideal = amountIn * 1e18 / price;

        uint256 out = v3.swapExactInputSingle(USDC, amountIn, 0);

        assertApproxEqRel(out, ideal * (1e6 - 500) / 1e6, 1e15, "~ amountIn / price - 0.05%");
        console.log("10,000 USDC -> WETH-wei:", out);
    }

    /*//////////////////////////////////////////////////////////////
                         2. 유동성 (NFT 포지션)
    //////////////////////////////////////////////////////////////*/

    function test_Liquidity_MintThenRemove() public {
        (int24 lower, int24 upper) = _narrowRange();

        (uint256 tokenId, uint128 liquidity, uint256 usedUsdc, uint256 usedWeth) =
            v3.mintPosition(lower, upper, _usdc(100_000), _weth(50));

        assertGt(liquidity, 0);
        assertEq(v3.positionLiquidity(tokenId), liquidity);

        (uint256 outUsdc, uint256 outWeth) = v3.removeLiquidity(tokenId, liquidity);

        // 즉시 빼면 넣은 만큼 돌아온다. 각 방향 1 wei 씩 내림 오차가 있을 수 있다.
        assertApproxEqAbs(outUsdc, usedUsdc, 2);
        assertApproxEqAbs(outWeth, usedWeth, 2);
        assertEq(v3.positionLiquidity(tokenId), 0);

        console.log("range ticks:", uint256(int256(lower)), "->", uint256(int256(upper)));
        console.log("used USDC-wei:", usedUsdc);
        console.log("used WETH-wei:", usedWeth);
    }

    /// @dev tick 은 "USDC 1개당 WETH" 의 로그다. 현재 tick 보다 "위" 구간은 WETH 의 달러 가격이
    ///      "더 낮은" 구간이고, 그 구간에는 USDC(token0) 만 들어간다.
    ///      WETH 가격이 내려와 이 구간에 닿으면 USDC 가 WETH 로 바뀐다 — 즉 지정가 매수 주문과 같다.
    function test_Liquidity_RangeAboveTickTakesOnlyUsdc() public {
        int24 base = (v3.spotTick() / SPACING) * SPACING;
        (,, uint256 usedUsdc, uint256 usedWeth) =
            v3.mintPosition(base + 100, base + 200, _usdc(100_000), _weth(10));

        assertGt(usedUsdc, 0);
        assertEq(usedWeth, 0, "no WETH above the tick");

        // 같은 구간을 달러 가격으로 보면 현재가보다 낮다.
        assertLt(
            v3.tickToUsdcPerWeth(base + 100), v3.spotUsdcPerWeth(), "range is BELOW spot in USD"
        );
    }

    /// @dev 반대로 현재 tick 보다 아래 구간에는 WETH(token1) 만 들어간다 — 지정가 매도 주문.
    function test_Liquidity_RangeBelowTickTakesOnlyWeth() public {
        int24 base = (v3.spotTick() / SPACING) * SPACING;
        (,, uint256 usedUsdc, uint256 usedWeth) =
            v3.mintPosition(base - 200, base - 100, _usdc(100_000), _weth(10));

        assertEq(usedUsdc, 0, "no USDC below the tick");
        assertGt(usedWeth, 0);
        assertGt(
            v3.tickToUsdcPerWeth(base - 100), v3.spotUsdcPerWeth(), "range is ABOVE spot in USD"
        );
    }

    /*//////////////////////////////////////////////////////////////
                            3. 수수료 계산
    //////////////////////////////////////////////////////////////*/

    /// @dev 이 풀은 프로토콜 수수료가 켜져 있다 (feeProtocol = 4 → 1/4 이 프로토콜 몫).
    function test_Fee_ProtocolTakesAQuarter() public view {
        assertEq(v3.protocolFeeDenominator(true), 4, "token0 side: 1/4");
        assertEq(v3.protocolFeeDenominator(false), 4, "token1 side: 1/4");

        // 10,000 USDC 스왑의 총 수수료 5 USDC 중 LP 는 3.75 USDC.
        assertEq(v3.lpFeeFor(_usdc(10_000), true), 3_750_000);
    }

    /// @dev 우리 포지션이 받는 수수료 = LP 전체 몫 × 우리 유동성 / 활성 유동성.
    function test_Fee_PositionEarnsItsShareOfLpFee() public {
        (int24 lower, int24 upper) = _narrowRange();
        (uint256 tokenId, uint128 ourL,,) =
            v3.mintPosition(lower, upper, _usdc(200_000), _weth(100));
        uint128 activeL = v3.POOL().liquidity(); // 우리 몫이 포함된 활성 유동성

        uint256 amountIn = _usdc(10_000);
        v3.swapExactInputSingle(USDC, amountIn, 0);

        (uint256 feeUsdc, uint256 feeWeth) = v3.collectFees(tokenId);
        uint256 expected = v3.lpFeeFor(amountIn, true) * ourL / activeL;

        assertApproxEqRel(feeUsdc, expected, 2e16, "share of the LP fee");
        assertEq(feeWeth, 0, "USDC->WETH swap pays fee in USDC only");

        console.log("our share of liquidity (bps):", uint256(ourL) * 10_000 / activeL);
        console.log("expected fee (USDC-wei):", expected);
        console.log("collected    (USDC-wei):", feeUsdc);
    }

    /*//////////////////////////////////////////////////////////////
                              4. 플래시론
    //////////////////////////////////////////////////////////////*/

    /// @dev 수수료 = 금액 × 0.05%, 올림. 1,000,000 USDC → 500 USDC.
    function test_Flash_FeeIsPoolFeeRoundedUp() public {
        uint256 amount = _usdc(1_000_000);
        uint256 before = _bal(USDC, address(v3));

        (uint256 fee0, uint256 fee1) = v3.flash(amount, 0);

        assertEq(fee0, v3.flashFee(amount));
        assertEq(fee0, _usdc(500));
        assertEq(fee1, 0);
        assertEq(before - _bal(USDC, address(v3)), fee0, "only the fee left");
    }

    function test_Flash_BothTokensAtOnce() public {
        (uint256 fee0, uint256 fee1) = v3.flash(_usdc(100_000), _weth(10));

        assertEq(fee0, _usdc(50));
        assertEq(fee1, 0.005 ether);
    }

    function test_RevertWhen_FlashCallbackCalledDirectly() public {
        vm.expectRevert(UniswapV3Actions.NotPool.selector);
        v3.uniswapV3FlashCallback(0, 0, abi.encode(uint256(0), uint256(0)));
    }

    /*//////////////////////////////////////////////////////////////
                               5. TWAP
    //////////////////////////////////////////////////////////////*/

    /// @dev 평균 tick = (누적[지금] - 누적[30분 전]) / 1800
    function test_Twap_MeanTickFromObserve() public view {
        uint32[] memory ago = new uint32[](2);
        ago[0] = 1800;
        ago[1] = 0;
        (int56[] memory cum,) = v3.POOL().observe(ago);

        int24 manual = int24((cum[1] - cum[0]) / 1800);
        assertEq(v3.twapTick(1800), manual);

        console.log("tickCumulative now :", uint256(int256(cum[1])));
        console.log("tickCumulative -30m:", uint256(int256(cum[0])));
        console.log("mean tick          :", uint256(int256(manual)));
    }

    function test_Twap_CloseToSpot() public view {
        uint256 spot = v3.spotUsdcPerWeth();
        uint256 twap = v3.twapUsdcPerWeth(1800);

        assertApproxEqRel(twap, spot, 1e16, "within 1% over 30 minutes");
        console.log("spot     (USDC per WETH):", spot);
        console.log("twap 30m (USDC per WETH):", twap);
    }

    /// @dev Uniswap 가격과 Aave 가 쓰는 Chainlink 가격을 대조한다.
    function test_Price_MatchesChainlinkWithinOnePercent() public view {
        uint256 uni = v3.spotUsdcPerWeth(); // 6자리
        uint256 chainlink =
            IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2).getAssetPrice(WETH); // 8자리

        assertApproxEqRel(uni * 100, chainlink, 1e16);
        console.log("Uniswap V3 (6dp):", uni);
        console.log("Chainlink  (8dp):", chainlink);
    }

    /// @dev tick 하나는 가격 0.01% (1.0001 배).
    function test_Price_TickToPrice() public view {
        int24 tick = v3.spotTick();
        uint256 atTick = v3.tickToUsdcPerWeth(tick);
        uint256 nextTick = v3.tickToUsdcPerWeth(tick + 1);

        // token1(WETH)/token0(USDC) 가격이 오르면 "WETH 1개당 USDC" 는 내려간다.
        assertApproxEqRel(atTick * 10_000 / nextTick, 10_001, 1e14, "1 tick = 1bp");
        assertApproxEqRel(atTick, v3.spotUsdcPerWeth(), 1e14);
    }
}
