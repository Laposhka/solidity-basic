// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DeFiBase, Tokens} from "../common/DeFiBase.sol";
import {
    IUniswapV3Pool,
    IUniswapV3FlashCallback,
    ISwapRouter,
    INonfungiblePositionManager
} from "../interfaces/IUniswapV3.sol";

// tick <-> 가격 수학은 V3 와 V4 가 같으므로 v4-core 의 라이브러리를 그대로 쓴다.
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title UniswapV3Actions
/// @notice 메인넷 USDC/WETH 0.05% V3 풀과 상호작용하는 예제.
///
///         1. 스왑         — SwapRouter.exactInputSingle
///         2. 유동성       — NFT 포지션 발행(mint) / 축소(decrease) / 수수료 회수(collect)
///         3. 수수료 계산   — 풀 수수료 0.05%, 그중 프로토콜 몫(feeProtocol) 제외분이 LP 몫
///         4. 플래시론     — pool.flash, 수수료 = 금액 × 풀 수수료 (올림)
///         5. TWAP         — pool.observe 로 평균 tick 을 구해 가격으로 변환
///
/// @dev V3 가격은 sqrtPriceX96 = √(token1/token0) × 2^96 으로 저장된다.
///      여기서 token0 = USDC(6자리), token1 = WETH(18자리) 이므로
///      raw 가격(token1/token0)은 "USDC-wei 1개당 WETH-wei" 이다.
contract UniswapV3Actions is DeFiBase, IUniswapV3FlashCallback {
    ISwapRouter public constant ROUTER = ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);
    INonfungiblePositionManager public constant NPM =
        INonfungiblePositionManager(0xC36442b4a4522E871399CD717aBDD847Ab11FE88);

    /// @dev 메인넷 USDC/WETH 0.05% 풀 — 가장 유동성이 깊은 풀.
    IUniswapV3Pool public constant POOL = IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    uint24 public constant FEE = 500; // 0.05%, 단위는 백만분율(pips)

    /// @dev 플래시 진행 중 표시와 결과.
    bool private _flashActive;
    uint256 public lastFlashFee0;
    uint256 public lastFlashFee1;

    error NotPool();
    error FlashNotActive();

    /*//////////////////////////////////////////////////////////////
                              1. 스왑
    //////////////////////////////////////////////////////////////*/

    /// @notice 단일 풀 exact-input 스왑.
    /// @dev sqrtPriceLimitX96 = 0 은 "가격 제한 없음". 최소 출력량(minOut)이 유일한 보호 장치다.
    function swapExactInputSingle(address tokenIn, uint256 amountIn, uint256 minOut)
        external
        onlyOwner
        returns (uint256 amountOut)
    {
        address tokenOut = tokenIn == Tokens.USDC ? Tokens.WETH : Tokens.USDC;
        _safeApprove(tokenIn, address(ROUTER), amountIn);

        amountOut = ROUTER.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: FEE,
                recipient: address(this),
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
                         2. 유동성 (NFT 포지션)
    //////////////////////////////////////////////////////////////*/

    /// @notice [tickLower, tickUpper] 구간에 유동성을 공급하고 NFT 를 받는다.
    /// @dev 구간이 현재 tick 을 포함하면 두 토큰이 모두 필요하고, 아니면 한 토큰만 들어간다.
    ///        구간이 현재 tick 보다 위  → token0(USDC) 만
    ///        구간이 현재 tick 보다 아래 → token1(WETH) 만
    ///      tick 은 token1/token0 = "USDC 1개당 WETH" 의 로그이므로, tick 이 오르면
    ///      WETH 의 달러 가격은 내려간다. 사람이 보는 가격 방향과 반대라는 점에 주의.
    ///      tick 은 tickSpacing(10)의 배수여야 한다.
    function mintPosition(int24 tickLower, int24 tickUpper, uint256 amountUsdc, uint256 amountWeth)
        external
        onlyOwner
        returns (uint256 tokenId, uint128 liquidity, uint256 usedUsdc, uint256 usedWeth)
    {
        _safeApprove(Tokens.USDC, address(NPM), amountUsdc);
        _safeApprove(Tokens.WETH, address(NPM), amountWeth);

        (tokenId, liquidity, usedUsdc, usedWeth) = NPM.mint(
            INonfungiblePositionManager.MintParams({
                token0: Tokens.USDC,
                token1: Tokens.WETH,
                fee: FEE,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: amountUsdc,
                amount1Desired: amountWeth,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp
            })
        );
    }

    /// @notice 포지션에 쌓인 수수료만 회수한다 (유동성은 그대로).
    /// @dev NPM.collect 는 포지션에 유동성이 있으면 내부에서 pool.burn(…, 0) 을 호출해
    ///      최신 수수료를 tokensOwed 에 반영한 뒤 전송한다. 따로 "찔러 줄" 필요가 없다.
    function collectFees(uint256 tokenId) external onlyOwner returns (uint256 feeUsdc, uint256 feeWeth) {
        (feeUsdc, feeWeth) = _collectAll(tokenId);
    }

    /// @notice 유동성을 빼고 원금과 수수료를 함께 회수한다.
    /// @dev V3 에서 유동성 제거는 두 단계다.
    ///        decreaseLiquidity — 토큰을 포지션의 tokensOwed 로 옮김 (아직 전송 안 됨)
    ///        collect           — tokensOwed 를 실제로 전송
    function removeLiquidity(uint256 tokenId, uint128 liquidity)
        external
        onlyOwner
        returns (uint256 amountUsdc, uint256 amountWeth)
    {
        NPM.decreaseLiquidity(
            INonfungiblePositionManager.DecreaseLiquidityParams({
                tokenId: tokenId,
                liquidity: liquidity,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp
            })
        );
        (amountUsdc, amountWeth) = _collectAll(tokenId);
    }

    function positionLiquidity(uint256 tokenId) external view returns (uint128 liquidity) {
        (,,,,,,, liquidity,,,,) = NPM.positions(tokenId);
    }

    /// @dev NPM 은 safeMint 를 쓰므로 계약이 NFT 를 받으려면 이 함수가 있어야 한다.
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    /*//////////////////////////////////////////////////////////////
                            3. 수수료 계산
    //////////////////////////////////////////////////////////////*/

    /// @notice 스왑 수수료 중 프로토콜이 가져가는 비율의 분모.
    /// @dev slot0.feeProtocol 의 하위 4비트는 token0, 상위 4비트는 token1 쪽이다.
    ///      값이 4 이면 수수료의 1/4 이 프로토콜 몫이고 LP 는 3/4 을 받는다. 0 이면 프로토콜 몫 없음.
    function protocolFeeDenominator(bool zeroForOne) public view returns (uint8) {
        (,,,,, uint8 feeProtocol,) = POOL.slot0();
        return zeroForOne ? feeProtocol % 16 : feeProtocol >> 4;
    }

    /// @notice amountIn 을 스왑할 때 LP 전체가 받는 수수료 (프로토콜 몫 제외).
    function lpFeeFor(uint256 amountIn, bool zeroForOne) public view returns (uint256) {
        uint256 totalFee = amountIn * FEE / 1_000_000;
        uint8 denom = protocolFeeDenominator(zeroForOne);
        return denom == 0 ? totalFee : totalFee - totalFee / denom;
    }

    /// @notice 플래시론 수수료. 풀 코드와 같이 올림 처리한다.
    function flashFee(uint256 amount) public pure returns (uint256) {
        return FullMath.mulDivRoundingUp(amount, FEE, 1_000_000);
    }

    /*//////////////////////////////////////////////////////////////
                              4. 플래시론
    //////////////////////////////////////////////////////////////*/

    /// @notice 풀에서 토큰을 빌리고 콜백에서 원금 + 수수료를 갚는다.
    /// @dev V2 플래시 스왑과 달리 V3 는 flash() 라는 전용 함수가 있고,
    ///      수수료를 콜백 인자(fee0, fee1)로 알려 준다.
    function flash(uint256 amountUsdc, uint256 amountWeth)
        external
        onlyOwner
        returns (uint256 fee0, uint256 fee1)
    {
        _flashActive = true;
        POOL.flash(address(this), amountUsdc, amountWeth, abi.encode(amountUsdc, amountWeth));
        _flashActive = false;
        return (lastFlashFee0, lastFlashFee1);
    }

    function uniswapV3FlashCallback(uint256 fee0, uint256 fee1, bytes calldata data) external override {
        if (msg.sender != address(POOL)) revert NotPool();
        if (!_flashActive) revert FlashNotActive();

        (uint256 amount0, uint256 amount1) = abi.decode(data, (uint256, uint256));

        // ------------------------------------------------------------
        // 빌린 토큰으로 할 일을 여기서 한다.
        // ------------------------------------------------------------

        lastFlashFee0 = fee0;
        lastFlashFee1 = fee1;

        // 풀은 콜백이 끝난 뒤 "잔고 ≥ 빌리기 전 잔고 + 수수료" 인지 확인한다.
        if (amount0 + fee0 > 0) _safeTransfer(Tokens.USDC, address(POOL), amount0 + fee0);
        if (amount1 + fee1 > 0) _safeTransfer(Tokens.WETH, address(POOL), amount1 + fee1);
    }

    /*//////////////////////////////////////////////////////////////
                         5. 가격 / TWAP
    //////////////////////////////////////////////////////////////*/

    function spotTick() public view returns (int24 tick) {
        (, tick,,,,,) = POOL.slot0();
    }

    /// @notice 현재 가격. WETH 1개당 USDC (소수 6자리).
    function spotUsdcPerWeth() external view returns (uint256) {
        (uint160 sqrtPriceX96,,,,,,) = POOL.slot0();
        return _sqrtPriceToUsdcPerWeth(sqrtPriceX96);
    }

    /// @notice secondsAgo 초 동안의 산술평균 tick.
    /// @dev observe 는 누적 tick(tick × 초의 합)을 돌려준다.
    ///        평균 tick = (누적[지금] - 누적[secondsAgo 전]) / secondsAgo
    ///      음수 tick 은 0 방향이 아니라 -∞ 방향으로 내림해야 한다 (OracleLibrary.consult 와 동일).
    function twapTick(uint32 secondsAgo) public view returns (int24 meanTick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = secondsAgo;
        secondsAgos[1] = 0;

        (int56[] memory tickCumulatives,) = POOL.observe(secondsAgos);
        int56 delta = tickCumulatives[1] - tickCumulatives[0];

        meanTick = int24(delta / int56(uint56(secondsAgo)));
        if (delta < 0 && (delta % int56(uint56(secondsAgo)) != 0)) meanTick--;
    }

    /// @notice secondsAgo 초 동안의 TWAP. WETH 1개당 USDC (소수 6자리).
    function twapUsdcPerWeth(uint32 secondsAgo) external view returns (uint256) {
        return tickToUsdcPerWeth(twapTick(secondsAgo));
    }

    /// @notice tick 을 "WETH 1개당 USDC" 로 바꾼다.
    function tickToUsdcPerWeth(int24 tick) public pure returns (uint256) {
        return _sqrtPriceToUsdcPerWeth(TickMath.getSqrtPriceAtTick(tick));
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    /// @dev raw 가격 P = (sqrtPriceX96 / 2^96)^2 = WETH-wei / USDC-wei.
    ///      WETH 1개(1e18 wei)의 USDC-wei 값 = 1e18 / P = 1e18 · 2^192 / sqrtPriceX96^2
    ///      sqrtPriceX96^2 는 최대 2^320 이 될 수 있지만 이 풀의 값(약 2^110)이면 2^256 안에 들어간다.
    function _sqrtPriceToUsdcPerWeth(uint160 sqrtPriceX96) internal pure returns (uint256) {
        uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
        return FullMath.mulDiv(1e18, 1 << 192, priceX192);
    }

    function _collectAll(uint256 tokenId) internal returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = NPM.collect(
            INonfungiblePositionManager.CollectParams({
                tokenId: tokenId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            })
        );
    }
}
