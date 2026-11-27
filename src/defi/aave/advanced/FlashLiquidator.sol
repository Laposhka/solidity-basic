// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "../../common/DeFiBase.sol";
import {UniswapSwaps} from "../../common/UniswapSwaps.sol";
import {FlashCallbackData, FlashAction} from "../../common/FlashCallback.sol";
import {IAaveV3Pool, IFlashLoanSimpleReceiver} from "../../interfaces/IAave.sol";

/// @title FlashLiquidator  (2단계 ⑥)
/// @notice 자기 자금 없이 Aave V3 의 WETH 담보 / USDC 부채 포지션을 청산하고 이익을 남긴다.
///
///         ① USDC 를 플래시론으로 빌린다
///         ② 그 USDC 로 대상의 부채를 대신 갚고 WETH 담보를 할인가(청산 보너스)에 받는다
///         ③ 받은 WETH 를 Uniswap 에서 USDC 로 판다
///         ④ 플래시론 원금 + 수수료를 갚고 남은 USDC 가 이익
///
/// @dev 이익 ≈ 갚은 부채 × (청산 보너스 중 청산자 몫) - 스왑 수수료·가격영향 - 플래시 수수료
///      Uniswap 스왑의 최소 수령량을 "상환액 + minProfit" 으로 두어, 이익이 모자라면 전체가 되돌려진다.
contract FlashLiquidator is UniswapSwaps, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    /// @dev 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500;

    /// @dev 마지막 청산 결과 (테스트와 관찰용).
    uint256 public lastDebtRepaid;
    uint256 public lastCollateralSeized;
    uint256 public lastFlashPremium;

    error NotPool();
    error FlashNotActive();

    event Liquidated(address indexed user, uint256 debtRepaid, uint256 collateralSeized, uint256 profit);

    /// @notice user 의 USDC 부채 debtToCover 만큼을 청산한다. 이익은 소유자에게 보낸다.
    /// @param debtToCover close factor 이하여야 한다 (HF ≥ 0.95 이면 부채의 50%).
    /// @param minProfit   이보다 적게 남으면 전체 revert (USDC 6자리).
    function liquidate(address user, uint256 debtToCover, uint256 minProfit)
        external
        onlyOwner
        returns (uint256 profit)
    {
        uint256 before = IERC20(USDC).balanceOf(address(this));
        POOL.flashLoanSimple(
            address(this),
            USDC,
            debtToCover,
            abi.encode(FlashCallbackData({action: FlashAction.LIQUIDATE, primary: minProfit, target: user})),
            0
        );
        profit = IERC20(USDC).balanceOf(address(this)) - before;

        if (profit > 0) _safeTransfer(USDC, owner, profit);
        emit Liquidated(user, lastDebtRepaid, lastCollateralSeized, profit);
    }

    function executeOperation(address, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();

        // 공유 FlashCallbackData: target = 청산 대상 user, primary = minProfit.
        FlashCallbackData memory d = abi.decode(data, (FlashCallbackData));
        uint256 owed = amount + premium;

        // ② 청산: 부채를 대신 갚고 WETH 를 받는다.
        _safeApprove(USDC, address(POOL), amount);
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));
        POOL.liquidationCall(WETH, USDC, d.target, amount, false);
        lastDebtRepaid = usdcBefore - IERC20(USDC).balanceOf(address(this));
        lastCollateralSeized = IERC20(WETH).balanceOf(address(this));
        lastFlashPremium = premium;

        // ③ 받은 WETH 를 판다. 최소 수령량이 이익을 보장한다(공유 믹스인에 위임).
        _swapV3ExactIn(WETH, USDC, UNI_FEE, lastCollateralSeized, owed + d.primary - (amount - lastDebtRepaid));

        // ④ 플래시론 상환 승인. 남는 USDC 가 이익이다.
        _safeApprove(USDC, address(POOL), owed);
        return true;
    }
}
