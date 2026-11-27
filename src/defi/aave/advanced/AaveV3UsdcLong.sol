// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, IWETH} from "../../common/DeFiBase.sol";
import {UniswapSwaps} from "../../common/UniswapSwaps.sol";
import {FlashCallbackData, FlashAction} from "../../common/FlashCallback.sol";
import {IAaveV3Pool, IAaveOracle, IFlashLoanSimpleReceiver} from "../../interfaces/IAave.sol";

/// @title AaveV3UsdcLong  (2단계 ④ ⑤)
/// @notice USDC 를 빌려 ETH 를 더 사는 "ETH 롱" 레버리지 포지션.
///
///         1단계와의 차이: 담보는 WETH, 부채는 USDC 라서 ETH 가격이 건강도(HF)를 직접 움직인다.
///           HF = 담보 WETH × ETH 가격 × 청산기준 / 부채 USDC
///         가격이 일정 수준 아래로 떨어지면 청산된다 — liquidationPrice() 가 그 가격을 알려 준다.
///
///         ④ openLong   : 플래시론 USDC → Uniswap 에서 WETH 로 스왑 → 담보 → USDC 를 빌려 상환
///         ⑤ rebalance  : HF 를 [1.2, 1.4] 범위로 유지. 누구나 호출할 수 있다(키퍼).
///                          HF < 1.2 → 담보 일부를 팔아 부채를 갚는다 (디레버리지)
///                          HF > 1.4 → USDC 를 더 빌려 WETH 를 산다   (리레버리지)
contract AaveV3UsdcLong is UniswapSwaps, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveOracle public constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    /// @dev USDC/WETH 0.05% 풀. 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500;

    uint256 public constant VARIABLE_RATE = 2;

    /// @dev 리밸런싱 범위와 목표.
    uint256 public constant LOW_HF = 1.2e18;
    uint256 public constant HIGH_HF = 1.4e18;
    uint256 public constant TARGET_HF = 1.3e18;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;

    /// @dev 오라클 가격 대비 허용하는 스왑 손실. 기본 1%.
    uint256 public maxSlippageBps = 100;

    // 열기 = FlashAction.OPEN,  디레버리지 = FlashAction.CLOSE (공유 타입으로 매핑).

    struct AccountData {
        uint256 totalCollateralBase;
        uint256 totalDebtBase;
        uint256 availableBorrowsBase;
        uint256 liquidationThreshold;
        uint256 ltv;
        uint256 healthFactor;
    }

    error ZeroAmount();
    error LeverageTooLow();
    error NotPool();
    error FlashNotActive();
    error NotHealthy();
    error InBand(uint256 healthFactor);
    error SlippageTooHigh();

    event Rebalanced(uint256 healthFactorBefore, uint256 healthFactorAfter, bool delevered);

    /*//////////////////////////////////////////////////////////////
                    ④ ETH 롱 열기
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 를 자기자금으로 targetLeverage 배 ETH 롱 포지션을 연다.
    /// @dev 흐름 (2 ETH, 3배 기준)
    ///        ① ETH 2 → WETH 2
    ///        ② WETH 4 개어치 USDC 를 플래시론으로 빌린다 (약 8,560 USDC)
    ///        ③ 콜백: USDC → WETH 스왑 (약 4 WETH)            → 보유 약 6 WETH
    ///        ④ 콜백: 6 WETH 를 담보로 넣고 USDC 를 빌려 플래시론 상환
    ///      결과: 담보 약 6 WETH, 부채 약 8,564 USDC.  스왑 수수료와 플래시 수수료만큼 3배에서 조금 벗어난다.
    function openLong(uint256 targetLeverage, uint256 minHealthFactor) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();
        if (targetLeverage <= WAD) revert LeverageTooLow();

        IWETH(WETH).deposit{value: msg.value}();

        uint256 wethToBuy = msg.value * (targetLeverage - WAD) / WAD;
        _flash(_usdcForWeth(wethToBuy), FlashAction.OPEN, minHealthFactor);
    }

    /*//////////////////////////////////////////////////////////////
                    ⑤ 리밸런싱
    //////////////////////////////////////////////////////////////*/

    /// @notice HF 가 범위를 벗어나면 목표(1.3)로 되돌린다. 범위 안이면 revert.
    /// @dev 누구나 호출할 수 있다. 호출자는 이익을 얻지 못하고 가스만 쓰지만,
    ///      포지션을 청산으로부터 지키는 "키퍼" 역할을 외부에 맡길 수 있다.
    function rebalance() external {
        uint256 hfBefore = accountData().healthFactor;

        if (hfBefore < LOW_HF) {
            _flash(_usdcFromBase(_deleverAmountBase()), FlashAction.CLOSE, 0);
        } else if (hfBefore > HIGH_HF) {
            _leverUp(_usdcFromBase(_leverAmountBase()));
        } else {
            revert InBand(hfBefore);
        }

        emit Rebalanced(hfBefore, accountData().healthFactor, hfBefore < LOW_HF);
    }

    /// @dev HF 를 목표로 낮추기 위해 갚아야 할 부채 x (USD).  담보도 x 만큼 판다고 보면
    ///        HF_t = LT·(C - x) / (D - x)   →   x = (HF_t·D - LT·C) / (HF_t - LT)
    function _deleverAmountBase() internal view returns (uint256) {
        AccountData memory d = accountData();
        uint256 lt = d.liquidationThreshold * WAD / BPS;
        return (TARGET_HF * d.totalDebtBase - lt * d.totalCollateralBase) / (TARGET_HF - lt);
    }

    /// @dev HF 를 목표로 내리기 위해 더 빌릴 부채 y (USD).  그 돈으로 같은 가치의 담보를 산다고 보면
    ///        HF_t = LT·(C + y) / (D + y)   →   y = (LT·C - HF_t·D) / (HF_t - LT)
    function _leverAmountBase() internal view returns (uint256) {
        AccountData memory d = accountData();
        uint256 lt = d.liquidationThreshold * WAD / BPS;
        return (lt * d.totalCollateralBase - TARGET_HF * d.totalDebtBase) / (TARGET_HF - lt);
    }

    /// @dev USDC 를 더 빌려 WETH 를 사서 담보로 넣는다.
    ///      "먼저 빌리고 나중에 담보" 순서로는 안 된다. 빌리는 순간에는 새 담보가 없어서
    ///      부채 / 담보가 LTV(81%)를 넘고 CollateralCannotCoverNewBorrow 로 거부된다.
    ///      그래서 열 때와 같은 순서(플래시론 → 스왑 → 담보 → 대출)로 처리한다.
    function _leverUp(uint256 usdcAmount) internal {
        _flash(usdcAmount, FlashAction.OPEN, 0);
    }

    function setMaxSlippageBps(uint256 bps) external onlyOwner {
        if (bps > 500) revert SlippageTooHigh();
        maxSlippageBps = bps;
    }

    /*//////////////////////////////////////////////////////////////
                    플래시론 콜백 (열기 / 디레버리지)
    //////////////////////////////////////////////////////////////*/

    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();

        FlashCallbackData memory f = abi.decode(data, (FlashCallbackData));
        uint256 owed = amount + premium;

        if (f.action == FlashAction.OPEN) {
            _onOpen(amount, owed, f.primary);
        } else {
            _onDelever(amount, owed);
        }

        _safeApprove(asset, address(POOL), owed);
        return true;
    }

    /// @dev 빌린 USDC 로 WETH 를 사고, 보유 WETH 전부를 담보로 넣은 뒤, 상환액만큼 USDC 를 빌린다.
    function _onOpen(uint256 amount, uint256 owed, uint256 minHealthFactor) internal {
        _swapExactIn(USDC, WETH, amount, _minOut(_wethForUsdc(amount)));
        _supply(WETH, IERC20(WETH).balanceOf(address(this)));
        POOL.borrow(USDC, owed, VARIABLE_RATE, 0, address(this));

        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
    }

    /// @dev 빌린 USDC 로 부채를 먼저 갚고(HF 상승), 그만큼의 WETH 를 꺼내 팔아 플래시론을 갚는다.
    ///      슬리피지 여유분만큼 WETH 를 더 팔아 남는 USDC 는 부채를 추가로 갚는 데 쓴다.
    function _onDelever(uint256 amount, uint256 owed) internal {
        _safeApprove(USDC, address(POOL), amount);
        POOL.repay(USDC, amount, VARIABLE_RATE, address(this));

        uint256 wethToSell = _wethForUsdc(owed) * (BPS + maxSlippageBps) / BPS;
        POOL.withdraw(WETH, wethToSell, address(this));
        uint256 got = _swapExactIn(WETH, USDC, wethToSell, owed);

        uint256 extra = got - owed;
        if (extra > 0) {
            _safeApprove(USDC, address(POOL), extra);
            POOL.repay(USDC, extra, VARIABLE_RATE, address(this));
        }
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    function accountData() public view returns (AccountData memory d) {
        (d.totalCollateralBase, d.totalDebtBase, d.availableBorrowsBase, d.liquidationThreshold, d.ltv, d.healthFactor)
        = POOL.getUserAccountData(address(this));
    }

    /// @notice 레버리지 (1e18 = 1배) = 담보가치 / 순자산.
    function leverage() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalCollateralBase * WAD / (d.totalCollateralBase - d.totalDebtBase);
    }

    /// @notice 순자산 (USD, 8자리).
    function equityBase() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalCollateralBase - d.totalDebtBase;
    }

    /// @notice 담보 WETH 수량 (오라클 가격으로 환산).
    function collateralWeth() public view returns (uint256) {
        return _wethFromBase(accountData().totalCollateralBase);
    }

    /// @notice HF 가 정확히 1 이 되는 ETH 가격 (USD, 8자리).
    /// @dev HF = 담보WETH × P × LT / 부채 = 1   →   P = 부채 / (담보WETH × LT)
    function liquidationPrice() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalDebtBase * WAD * BPS / (collateralWeth() * d.liquidationThreshold);
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _flash(uint256 amount, FlashAction action, uint256 minHealthFactor) internal {
        POOL.flashLoanSimple(
            address(this),
            USDC,
            amount,
            abi.encode(FlashCallbackData({action: action, primary: minHealthFactor, target: address(0)})),
            0
        );
    }

    function _supply(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.supply(asset, amount, address(this), 0);
    }

    /// @dev single-hop 스왑. 공유 믹스인에 위임한다(minOut 은 호출자가 오라클로 계산).
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256)
    {
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, minOut);
    }

    /// @dev 오라클 기준 예상량에서 허용 슬리피지를 뺀 최소 수령량.
    function _minOut(uint256 expected) internal view returns (uint256) {
        return expected * (BPS - maxSlippageBps) / BPS;
    }

    /// @dev 가격은 모두 USD 8자리. USDC 6자리, WETH 18자리.
    function _usdcForWeth(uint256 wethAmount) internal view returns (uint256) {
        return wethAmount * ORACLE.getAssetPrice(WETH) / ORACLE.getAssetPrice(USDC) / 1e12;
    }

    function _wethForUsdc(uint256 usdcAmount) internal view returns (uint256) {
        return usdcAmount * 1e12 * ORACLE.getAssetPrice(USDC) / ORACLE.getAssetPrice(WETH);
    }

    function _usdcFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e6 / ORACLE.getAssetPrice(USDC);
    }

    function _wethFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e18 / ORACLE.getAssetPrice(WETH);
    }
}
