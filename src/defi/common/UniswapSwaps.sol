// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DeFiBase} from "./DeFiBase.sol";
import {ISwapRouter} from "../interfaces/IUniswapV3.sol";
import {IUniswapV2Router02} from "../interfaces/IUniswapV2.sol";

/// @title UniswapSwaps
/// @notice Uniswap V2/V3 스왑 헬퍼 모음(믹스인). 예전에는 거의 같은 스왑 본문이
///         여러 계약에 복사돼 있었는데(특히 V3 exactInputSingle 이 7벌), 이 추상 계약으로 합쳐
///         `is UniswapSwaps` 로 상속해 재사용한다.
///
/// @dev 정책(수수료 티어 fee, 슬리피지 minOut/maxIn)은 호출자가 파라미터로 넘긴다.
///      - 어떤 호출자는 오라클 환산으로 minOut 을 계산하고, 어떤 데모는 0 을 넘긴다.
///      - fee 를 상수로 박지 않아 USDC/WETH(500) 외의 풀에도 그대로 쓸 수 있다.
///      deadline = block.timestamp 는 "이 트랜잭션 안에서" 라는 뜻. 소유자 트랜잭션 안에서만
///      스왑하므로 minOut/maxIn 이 실질적인 보호막이다.
abstract contract UniswapSwaps is DeFiBase {
    /// @notice 원조 V3 SwapRouter (deadline 필드가 있는 버전).
    ISwapRouter public constant UNI_V3_ROUTER =
        ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);
    /// @notice Uniswap V2 Router02.
    IUniswapV2Router02 public constant UNI_V2_ROUTER =
        IUniswapV2Router02(0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D);

    // ───────────────────────── Uniswap V3 ─────────────────────────

    /// @dev 단일 풀(single-hop) exact-in. amountIn 을 내고 최소 minOut 을 받는다.
    function _swapV3ExactIn(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountIn,
        uint256 minOut
    ) internal returns (uint256) {
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), amountIn);
        return UNI_V3_ROUTER.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: address(this),
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
    }

    /// @dev 단일 풀 exact-out. amountOut 을 정확히 받고, 내는 양은 maxIn 이하. 남은 승인은 0 으로 지운다.
    function _swapV3ExactOut(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountOut,
        uint256 maxIn
    ) internal returns (uint256 amountIn) {
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), maxIn);
        amountIn = UNI_V3_ROUTER.exactOutputSingle(
            ISwapRouter.ExactOutputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: address(this),
                deadline: block.timestamp,
                amountOut: amountOut,
                amountInMaximum: maxIn,
                sqrtPriceLimitX96: 0
            })
        );
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), 0);
    }

    /// @dev 여러 풀을 거치는 exact-in. path = abi.encodePacked(tokenIn, fee, mid, fee, tokenOut ...).
    function _swapV3ExactInPath(
        bytes memory path,
        address tokenIn,
        uint256 amountIn,
        uint256 minOut
    ) internal returns (uint256) {
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), amountIn);
        return UNI_V3_ROUTER.exactInput(
            ISwapRouter.ExactInputParams({
                path: path,
                recipient: address(this),
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: minOut
            })
        );
    }

    /// @dev 여러 풀을 거치는 exact-out. path 는 거꾸로("나오는 → 들어가는") 적는다. 남은 승인은 지운다.
    function _swapV3ExactOutPath(
        bytes memory path,
        address tokenIn,
        uint256 amountOut,
        uint256 maxIn
    ) internal returns (uint256 amountIn) {
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), maxIn);
        amountIn = UNI_V3_ROUTER.exactOutput(
            ISwapRouter.ExactOutputParams({
                path: path,
                recipient: address(this),
                deadline: block.timestamp,
                amountOut: amountOut,
                amountInMaximum: maxIn
            })
        );
        _safeApprove(tokenIn, address(UNI_V3_ROUTER), 0);
    }

    // ───────────────────────── Uniswap V2 ─────────────────────────

    /// @dev V2 Router 를 통한 single-hop exact-in.
    function _swapV2ExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256 amountOut)
    {
        _safeApprove(tokenIn, address(UNI_V2_ROUTER), amountIn);
        address[] memory path = new address[](2);
        path[0] = tokenIn;
        path[1] = tokenOut;
        uint256[] memory amounts = UNI_V2_ROUTER.swapExactTokensForTokens(
            amountIn, minOut, path, address(this), block.timestamp
        );
        amountOut = amounts[amounts.length - 1];
    }
}
