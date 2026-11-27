// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {UniswapV2Actions} from "../../src/defi/uniswap/UniswapV2Actions.sol";

contract UniswapV2ActionsForkTest is ForkBase {
    UniswapV2Actions internal v2;

    function setUp() public {
        _fork();
        v2 = new UniswapV2Actions();
        _fund(USDC, address(v2), _usdc(1_000_000));
        _fund(WETH, address(v2), _weth(500));
    }

    /// @dev k = reserve0 × reserve1
    function _k() internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = v2.PAIR().getReserves();
        return uint256(r0) * uint256(r1);
    }

    /*//////////////////////////////////////////////////////////////
                          1. 수수료 계산
    //////////////////////////////////////////////////////////////*/

    /// @dev 직접 구현한 getAmountOut 이 라우터 결과와 정확히 같아야 한다.
    function test_Fee_GetAmountOutMatchesRouter() public view {
        address[] memory path = new address[](2);
        path[0] = USDC;
        path[1] = WETH;

        uint256 fromRouter = v2.ROUTER().getAmountsOut(_usdc(10_000), path)[1];
        uint256 ours = v2.quote(USDC, _usdc(10_000));

        assertEq(ours, fromRouter, "same formula as UniswapV2Library");
    }

    /// @dev 수수료가 없을 때와 비교하면 출력이 약 0.3% 줄어든다.
    function test_Fee_OutputIsAbout0_3PercentLess() public view {
        (uint112 r0, uint112 r1,) = v2.PAIR().getReserves();
        uint256 amountIn = _usdc(1_000); // 작은 금액이라 가격 영향은 무시할 수준

        uint256 withFee = v2.getAmountOut(amountIn, r0, r1);
        uint256 noFee = v2.getAmountOutWithoutFee(amountIn, r0, r1);
        uint256 lossBps = (noFee - withFee) * 10_000 / noFee;

        assertEq(lossBps, 29, "~0.3% (29.9bps, rounded down)");
        console.log("no fee   (WETH-wei):", noFee);
        console.log("with fee (WETH-wei):", withFee);
    }

    /// @dev getAmountIn 은 getAmountOut 의 역함수다.
    function test_Fee_GetAmountInIsInverse() public view {
        (uint112 r0, uint112 r1,) = v2.PAIR().getReserves();
        uint256 wantOut = 1e18; // 1 WETH

        uint256 needIn = v2.getAmountIn(wantOut, r0, r1);
        uint256 gotOut = v2.getAmountOut(needIn, r0, r1);

        assertGe(gotOut, wantOut, "enough input");
        assertLt(v2.getAmountOut(needIn - 1, r0, r1), wantOut, "and not one wei more");
    }

    /*//////////////////////////////////////////////////////////////
                              2. 스왑
    //////////////////////////////////////////////////////////////*/

    function test_Swap_ViaRouter() public {
        uint256 amountIn = _usdc(10_000);
        uint256 expected = v2.quote(USDC, amountIn);
        uint256 wethBefore = _bal(WETH, address(v2));

        uint256 out = v2.swapViaRouter(USDC, amountIn, expected);

        assertEq(out, expected);
        assertEq(_bal(WETH, address(v2)) - wethBefore, out);
        console.log("10,000 USDC -> WETH-wei:", out);
    }

    /// @dev 수수료가 풀에 남으므로 스왑 후 k 가 커진다.
    function test_Swap_Direct_KGrowsByTheFee() public {
        uint256 kBefore = _k();
        uint256 out = v2.swapDirect(USDC, _usdc(100_000), 0);
        uint256 kAfter = _k();

        assertGt(out, 0);
        assertGt(kAfter, kBefore, "fee stays in the pool");
        console.log("k growth (ppm):", (kAfter - kBefore) * 1e6 / kBefore);
    }

    /*//////////////////////////////////////////////////////////////
                          3. 유동성 추가 / 제거
    //////////////////////////////////////////////////////////////*/

    /// @dev 발행 LP = min(Δx·S/x, Δy·S/y). 라우터는 비율이 맞는 쪽만 다 쓰고 나머지는 남긴다.
    function test_Liquidity_AddMintsLpByFormula() public {
        (uint112 r0, uint112 r1,) = v2.PAIR().getReserves();
        uint256 supplyBefore = v2.PAIR().totalSupply();

        (uint256 usedUsdc, uint256 usedWeth, uint256 lp) =
            v2.addLiquidity(_usdc(100_000), _weth(100));

        uint256 byUsdc = usedUsdc * supplyBefore / r0;
        uint256 byWeth = usedWeth * supplyBefore / r1;
        uint256 expected = byUsdc < byWeth ? byUsdc : byWeth;

        // feeTo 가 켜져 있어 mint 직전에 프로토콜 몫 LP 가 먼저 발행되므로 아주 작은 차이가 날 수 있다.
        assertApproxEqRel(lp, expected, 1e14, "LP minted by formula");
        assertEq(v2.lpBalance(), lp);

        console.log("used USDC:", usedUsdc);
        console.log("used WETH:", usedWeth);
        console.log("LP minted:", lp);
    }

    function test_Liquidity_RemoveReturnsTheShare() public {
        (uint256 usedUsdc, uint256 usedWeth, uint256 lp) =
            v2.addLiquidity(_usdc(100_000), _weth(100));

        (uint256 outUsdc, uint256 outWeth) = v2.removeLiquidity(lp);

        // 즉시 빼면 넣은 만큼(반올림 오차 제외) 돌아온다.
        assertApproxEqRel(outUsdc, usedUsdc, 1e14);
        assertApproxEqRel(outWeth, usedWeth, 1e14);
        assertEq(v2.lpBalance(), 0);
    }

    /// @dev LP 1개가 대표하는 √k 가 스왑 수수료만큼 커진다. 이것이 LP 수익의 정체다.
    function test_Liquidity_FeesGrowValuePerLpToken() public {
        v2.addLiquidity(_usdc(100_000), _weth(100));

        uint256 perLpBefore = _sqrt(_k()) * 1e18 / v2.PAIR().totalSupply();

        // 같은 크기로 왕복 스왑 → 가격은 거의 제자리, 수수료만 남는다.
        uint256 wethOut = v2.swapDirect(USDC, _usdc(200_000), 0);
        v2.swapDirect(WETH, wethOut, 0);

        uint256 perLpAfter = _sqrt(_k()) * 1e18 / v2.PAIR().totalSupply();

        assertGt(perLpAfter, perLpBefore, "each LP token is worth more");
        console.log("sqrt(k) per LP growth (ppm):", (perLpAfter - perLpBefore) * 1e6 / perLpBefore);
    }

    /*//////////////////////////////////////////////////////////////
                              4. 플래시 스왑
    //////////////////////////////////////////////////////////////*/

    /// @dev 수수료 = out·1000/997 + 1 - out ≈ 0.3009%
    function test_FlashSwap_FeeIs3Over997() public {
        uint256 amount = _usdc(1_000_000);
        uint256 balBefore = _bal(USDC, address(v2));

        uint256 fee = v2.flashSwap(USDC, amount);

        assertEq(fee, amount * 1000 / 997 + 1 - amount, "exact repay formula");
        assertEq(balBefore - _bal(USDC, address(v2)), fee, "only the fee left the contract");
        assertEq(
            v2.lastFlashBalanceDuring(), balBefore + amount, "funds really arrived mid-callback"
        );

        console.log("borrowed (USDC):", amount / 1e6);
        console.log("fee   (USDC-wei):", fee);
        console.log("fee rate (bps x100):", fee * 1_000_000 / amount);
    }

    function test_RevertWhen_FlashCallbackCalledDirectly() public {
        vm.expectRevert(UniswapV2Actions.NotPair.selector);
        v2.uniswapV2Call(address(v2), 1, 0, abi.encode(USDC, uint256(1)));
    }

    /*//////////////////////////////////////////////////////////////
                               5. TWAP
    //////////////////////////////////////////////////////////////*/

    /// @dev 거래가 없으면 가격이 일정하므로 TWAP = 현재가.
    function test_Twap_EqualsSpotWhenNoTrades() public {
        v2.snapshot();
        vm.warp(block.timestamp + 1 hours);

        uint256 twap = v2.twapUsdcPerWeth();
        uint256 spot = v2.spotUsdcPerWeth();

        assertApproxEqRel(twap, spot, 1e12, "flat price -> twap == spot");
        console.log("spot (USDC per WETH, 6dp):", spot);
        console.log("twap (USDC per WETH, 6dp):", twap);
    }

    /// @dev 30분 뒤 큰 거래로 가격을 올리고 다시 30분. TWAP 은 이전 가격과 새 가격의 중간쯤이다.
    ///      한 블록의 조작으로는 TWAP 을 크게 움직일 수 없다는 것이 TWAP 오라클의 핵심이다.
    function test_Twap_LagsBehindAPriceJump() public {
        uint256 spotBefore = v2.spotUsdcPerWeth();
        v2.snapshot();

        vm.warp(block.timestamp + 30 minutes);
        v2.swapDirect(USDC, _usdc(900_000), 0); // USDC 를 넣고 WETH 를 빼면 WETH 가격 상승
        uint256 spotAfter = v2.spotUsdcPerWeth();

        vm.warp(block.timestamp + 30 minutes);
        uint256 twap = v2.twapUsdcPerWeth();

        assertGt(spotAfter, spotBefore, "price moved up");
        assertGt(twap, spotBefore, "twap moved a bit");
        assertLt(twap, spotAfter, "but lags the spot");
        assertApproxEqRel(twap, (spotBefore + spotAfter) / 2, 1e15, "half the time at each price");

        console.log("spot before:", spotBefore);
        console.log("spot after :", spotAfter);
        console.log("twap 1h    :", twap);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = x / 2 + 1;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }
}
