// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {UniswapV2Actions} from "../../src/defi/uniswap/UniswapV2Actions.sol";

contract UniswapV2ActionsForkTest is ForkBase {
    /*//////////////////////////////////////////////////////////////
          주요 V2 페어 = LP 토큰 (Factory.getPair 로 확인)
          기초 토큰 WETH·USDC·USDT·DAI·WBTC 는 ForkBase 에 있다.
          token0 은 주소가 작은 쪽: USDC·DAI·WBTC < WETH < USDT
    //////////////////////////////////////////////////////////////*/

    address internal constant PAIR_USDC_WETH = 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc;
    address internal constant PAIR_WETH_USDT = 0x0d4a11d5EEaaC28EC3F61d100daF4d40471f1852;
    address internal constant PAIR_DAI_WETH = 0xA478c2975Ab1Ea89e8196811F51A7B7Ade33eB11;
    address internal constant PAIR_WBTC_WETH = 0xBb2b8038a1640196FbE3e38816F3e67Cba72D940;

    UniswapV2Actions internal v2;

    function setUp() public {
        _fork();
        v2 = new UniswapV2Actions();

        _fund(USDC, address(v2), _usdc(1_000_000));
        _fund(WETH, address(v2), _weth(500));
    }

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
        uint256 amountIn = _usdc(1000);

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
}
