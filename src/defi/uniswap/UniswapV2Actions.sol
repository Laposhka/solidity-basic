// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DeFiBase, IERC20, Tokens} from "../common/DeFiBase.sol";
import {IUniswapV2Pair, IUniswapV2Router02, IUniswapV2Callee} from "../interfaces/IUniswapV2.sol";

contract UniswapV2Actions is DeFiBase, IUniswapV2Callee {
    IUniswapV2Router02 public constant ROUTER = IUniswapV2Router02(0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D);
    IUniswapV2Pair public constant PAIR = IUniswapV2Pair(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc);

    uint256 public constant FEE_NUMERATOR = 997;
    uint256 public constant FEE_DENOMINATOR = 1000;

    /*//////////////////////////////////////////////////////////////
                              상태 변수
    //////////////////////////////////////////////////////////////*/

    /// @dev TWAP 기준점. snapshot() 때 기록하고 twapUsdcPerWeth() 에서 비교한다.
    uint256 public snapPrice1Cumulative;
    uint32 public snapTimestamp;

    bool private _flashActive;
    uint256 public lastFlashFee;
    uint256 public lastFlashBalanceDuring;

    error FlashNotActive();
    error NotPair();
    error SlippageExceeded();
    error NoTimeElapsed();

    event FlashSwapped(address token, uint256 borrowed, uint256 fee);

    /*//////////////////////////////////////////////////////////////
                         1. 수수료 계산 (순수 함수)
    //////////////////////////////////////////////////////////////*/

    /// @notice 입력량이 주어졌을 때 받을 출력량. UniswapV2Library 와 똑같은 식.
    /// @dev  (x + 0.997·Δx) · (y - Δy) = x · y  를 Δy 에 대해 풀면:
    ///
    ///        Δy = 0.997·Δx · y / (x + 0.997·Δx)
    ///
    ///       정수 연산을 위해 분자·분모에 1000 을 곱한 형태로 쓴다.
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256)
    {
        uint256 amountInWithFee = amountIn * FEE_NUMERATOR;
        uint256 numerator = amountInWithFee * reserveOut;
        uint256 denominator = reserveIn * FEE_DENOMINATOR + amountInWithFee;
        return numerator / denominator;
    }

    /// @notice 원하는 출력량을 얻는 데 필요한 입력량. 마지막 +1 은 내림 오차를 보정한다.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256)
    {
        uint256 numerator = reserveIn * amountOut * FEE_DENOMINATOR;
        uint256 denominator = (reserveOut - amountOut) * FEE_NUMERATOR;
        return numerator / denominator + 1;
    }

    /// @notice 수수료가 없다고 가정했을 때의 출력량. getAmountOut 과의 차이가 곧 수수료 효과다.
    function getAmountOutWithoutFee(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256)
    {
        return amountIn * reserveOut / (reserveIn + amountIn);
    }

    /*//////////////////////////////////////////////////////////////
                              2. 스왑
    //////////////////////////////////////////////////////////////*/

    /// @notice 라우터를 거쳐 스왑한다. 라우터가 견적·전송·페어 호출을 대신 처리한다.
    function swapViaRouter(address tokenIn, uint256 amountIn, uint256 minOut)
        external
        onlyOwner
        returns (uint256 amountOut)
    {
        address tokenOut = _other(tokenIn);
        _safeApprove(tokenIn, address(ROUTER), amountIn);

        address[] memory path = new address[](2);

        path[0] = tokenIn;
        path[1] = tokenOut;

        uint256[] memory amounts = 
            ROUTER.swapExactTokensForTokens(amountIn, minOut, path, address(this), block.timestamp);
        amountOut = amounts[1];
    }

    /// @notice 라우터 없이 페어를 직접 호출해 스왑한다.
    /// @dev V2 페어는 "먼저 토큰을 보내고, 그 다음 swap() 으로 꺼낸다" 는 방식이다.
    ///      페어는 swap() 끝에서 잔고로 입력량을 역산해 k 가 줄지 않았는지만 확인한다.
    function swapDirect(address tokenIn, uint256 amountIn, uint256 minOut)
        external
        onlyOwner
        returns (uint256 amountOut)
    {
        amountOut = quote(tokenIn, amountIn);
        if(amountOut < minOut)  revert SlippageExceeded();

        _safeTransfer(tokenIn, address(PAIR), amountIn);

        (uint256 amount0Out, uint256 amount1Out) = 
            (tokenIn == Tokens.USDC ? (uint256(0), amountOut) : (amountOut, uint256(0)));
        PAIR.swap(amount0Out, amount1Out, address(this), "");
    }

    /*//////////////////////////////////////////////////////////////
                           3. 유동성 추가 / 제거
    //////////////////////////////////////////////////////////////*/

    /// @notice 두 토큰을 현재 비율대로 맡기고 LP 토큰을 받는다.
    /// @dev 라우터는 현재 준비금 비율에 맞춰 두 금액 중 하나를 줄인다. 남는 쪽은 그대로 남는다.
    ///      발행되는 LP 토큰 = min(Δx · 총공급 / x, Δy · 총공급 / y)
    ///
    ///      예제를 단순하게 하려고 최소 수량을 0 으로 두었다. 실전에서는 반드시 슬리피지
    ///      하한을 걸어야 한다 — 그렇지 않으면 샌드위치 공격에 노출된다.
    function addLiquidity(uint256 amountUsdc, uint256 amountWeth)
        external
        onlyOwner
        returns (uint256 usedUsdc, uint256 usedWeth, uint256 liquidity)
    {
        _safeApprove(Tokens.USDC, address(ROUTER), amountUsdc);
        _safeApprove(Tokens.WETH, address(ROUTER), amountWeth);
        (usedUsdc, usedWeth, liquidity) = 
            ROUTER.addLiquidity(Tokens.USDC, Tokens.WETH, amountUsdc, amountWeth, 0, 0, address(this), block.timestamp);
    }

    function removeLiquidity(uint256 liquidity) 
        external
        onlyOwner
        returns (uint256 amountUsdc, uint256 amountWeth)
    {
        _safeApprove(address(PAIR), address(ROUTER), liquidity);
        (amountUsdc, amountWeth) = 
            ROUTER.removeLiquidity(Tokens.USDC, Tokens.WETH, liquidity, 0, 0, address(this), block.timestamp);   
    }

    function lpBalance() external view returns (uint256) {
        return PAIR.balanceOf(address(this));
    }

    /*//////////////////////////////////////////////////////////////
                              4. 플래시 스왑
    //////////////////////////////////////////////////////////////*/

    /// @notice 페어에서 토큰을 먼저 받고, 콜백 안에서 수수료를 얹어 갚는다.
    /// @dev swap() 의 data 인자가 비어 있지 않으면 페어는 토큰을 보낸 직후
    ///      받는 쪽의 uniswapV2Call 을 호출한다. 콜백이 끝난 뒤 k 검사가 실행되므로
    ///      그 전에만 갚으면 된다.
    function flashSwap(address token, uint256 amount) external onlyOwner returns (uint256 fee) {
        (uint256 amount0Out, uint256 amount1Out) = 
            (token == Tokens.USDC ? (amount, uint256(0)) : (uint256(0), amount));

        _flashActive = true;
        PAIR.swap(amount0Out, amount1Out, address(this), abi.encode(token, amount));
        _flashActive = false;

        fee = lastFlashFee;
    }

    /// @dev 같은 토큰으로 갚을 때 필요한 상환액:
    ///
    ///        (x - out + repay)·1000 - repay·3 ≥ x·1000   →   repay ≥ out · 1000 / 997
    ///
    ///      그래서 수수료율은 0.3% 가 아니라 3/997 ≈ 0.3009% 이다.
    function uniswapV2Call(address sender, uint256, uint256, bytes calldata data) external override {
        if(msg.sender != address(PAIR)) revert NotPair();
        if(sender != address(this) || !_flashActive) revert FlashNotActive();

        (address token, uint256 amount) = abi.decode(data, (address, uint256));
        lastFlashBalanceDuring = _balanceOf(token);
        
        uint256 repay = _flashRepayAmount(amount);
        lastFlashFee = repay - amount;
        _safeTransfer(token, address(PAIR), repay);

        emit FlashSwapped(token, amount, lastFlashFee);
    }

    function _flashRepayAmount(uint256 amount) internal pure returns (uint256) {
        return amount * FEE_DENOMINATOR / FEE_NUMERATOR + 1;
    }

    /*//////////////////////////////////////////////////////////////
                               5. TWAP
    //////////////////////////////////////////////////////////////*/

    /// @notice 현재 시각까지의 누적 가격. 이번 블록에 거래가 없었으면 마지막 준비금으로
    ///         경과 시간만큼 더해 준다 (UniswapV2OracleLibrary 와 같은 방식).
    /// @dev price1Cumulative 는 "token1 1개당 token0" 가격(UQ112x112)을 초 단위로 적분한 값이다.
    ///      값이 넘치는(overflow) 것은 설계상 의도된 것이며, 차를 구할 때는 unchecked 로 계산한다.
    function currentCumulativePrice1() public view returns (uint256 price1Cumulative, uint32 blockTimestamp) {
        blockTimestamp = uint32(block.timestamp);
        price1Cumulative = PAIR.price1CumulativeLast();

        (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast) = PAIR.getReserves();
        if(blockTimestamp != blockTimestampLast) {
            unchecked {
                uint32 elapsed = blockTimestamp - blockTimestampLast;
                price1Cumulative += (uint256(reserve0) << 112) / reserve1 * elapsed;
            }
        }
    }

    /// @notice TWAP 기준점을 기록한다.
    function snapshot() external {
        (snapPrice1Cumulative, snapTimestamp) = currentCumulativePrice1();
    }

    /// @notice 기준점 이후의 시간가중평균가격. WETH 1개당 USDC (소수 6자리).
    /// @dev 평균가(UQ112x112) = (현재 누적 - 기준 누적) / 경과 시간
    ///      USDC-wei / WETH-wei 비율이므로 1e18 을 곱해 "WETH 1개당 USDC-wei" 로 바꾼다.
    function twapUsdcPerWeth() external view returns (uint256) {
        (uint256 cumNow, uint32 tsNow) = currentCumulativePrice1();
        uint32 elapsed;
        uint256 avgX112;
        unchecked {
            elapsed = tsNow - snapTimestamp;
            if (elapsed == 0) revert NoTimeElapsed();
            avgX112 = (cumNow - snapPrice1Cumulative) / elapsed;
        }
        return (avgX112 * 1e18) >> 112;
    }

    /// @notice 현재 준비금으로 본 즉시 가격. WETH 1개당 USDC (소수 6자리).
    function spotUsdcPerWeth() public view returns (uint256) {
        (uint112 reserve0, uint112 reserve1,) = PAIR.getReserves();
        return uint256(reserve0) * 1e18 / reserve1;
    }


    /// @notice 현재 준비금(reserve) 기준 견적.
    function quote(address tokenIn, uint256 amountIn) public view returns (uint256) {
        (uint256 reserveIn, uint256 reserveOut) = _reservesFor(tokenIn);
        return getAmountOut(amountIn, reserveIn, reserveOut);
    }

    function _reservesFor(address tokenIn) internal view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint112 reserve0, uint112 reserve1,) = PAIR.getReserves();
        (reserveIn, reserveOut) = tokenIn == Tokens.USDC
            ? (uint256(reserve0), uint256(reserve1))
            : (uint256(reserve1), uint256(reserve0));
    }

    function _other(address token) internal pure returns (address){
        return token == Tokens.USDC ? Tokens.WETH : Tokens.USDC;
    }
}