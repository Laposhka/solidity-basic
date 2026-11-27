// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Tokens} from "../common/DeFiBase.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {FlashCallbackData, FlashAction} from "../common/FlashCallback.sol";
import {
    IAaveV3Pool,
    IAaveV3DataProvider,
    IAaveOracle,
    IFlashLoanSimpleReceiver
} from "../interfaces/IAave.sol";

/// @title AaveV3Actions
/// @notice 메인넷 Aave V3 (Ethereum Core 시장)과 상호작용하는 예제.
///
///         1. 예치 / 인출       — supply / withdraw  (aToken 이 예치 증서)
///         2. 대출 / 상환       — borrow / repay     (variableDebtToken 이 부채 증서)
///         3. 건강도(HF)        — Σ(담보 × 청산기준) / 부채,  1 미만이면 청산 대상
///         4. 이용률(U)         — 총부채 / 총예치,  U 가 오르면 금리도 오른다
///         5. 레버리지          — 담보 → 대출 → 스왑 → 재담보 를 반복
///         6. 청산              — 부채 일부를 대신 갚고 담보를 할인가에 받는다
///         7. 플래시론          — flashLoanSimple, 수수료 0.05%
///
/// @dev 단위 정리
///      - 계정 합계(getUserAccountData): USD, 소수 8자리 ("base currency")
///      - healthFactor: 1e18 = 1.0
///      - ltv, liquidationThreshold: 만분율(bps). 8100 = 81%
///      - 금리(rate): ray = 1e27
///
///      이 시장에서 WETH 는 담보 가능(LTV 81%), USDC 는 LTV 0 이라 담보로는 대출할 수 없다.
///      그래서 예제는 "WETH 담보 → USDC 대출" 방향으로 진행한다.
contract AaveV3Actions is UniswapSwaps, IFlashLoanSimpleReceiver {
    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IAaveOracle public constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    /// @dev 레버리지 루프/청산에서 스왑할 때 쓰는 Uniswap V3 풀 수수료(0.05%).
    ///      라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500;

    uint256 public constant VARIABLE_RATE = 2;
    uint256 public constant BPS = 10_000;

    struct AccountData {
        uint256 totalCollateralBase; // USD, 8자리
        uint256 totalDebtBase; //       USD, 8자리
        uint256 availableBorrowsBase; // 지금 더 빌릴 수 있는 한도
        uint256 liquidationThreshold; // 가중평균 청산기준 (bps)
        uint256 ltv; //                 가중평균 LTV (bps)
        uint256 healthFactor; //        1e18 = 1.0
    }

    /// @dev 플래시론 진행 중 표시와 결과.
    bool private _flashActive;
    uint256 public lastFlashPremium;
    uint256 public lastFlashBalanceDuring;

    /// @dev flash-청산 결과 및 콜백이 참조하는 임시값(담보자산/스왑 수수료). 호출 사이에만 유효.
    uint256 public lastFlashProfit;
    uint256 public lastDebtRepaid;
    uint256 public lastCollateralSeized;
    address private _liqCollateral;
    uint24 private _liqFee;

    error NotPool();
    error FlashNotActive();
    error NotProfitable();

    /*//////////////////////////////////////////////////////////////
                          1. 예치 / 인출
    //////////////////////////////////////////////////////////////*/

    /// @notice 자산을 예치한다. 같은 양의 aToken 을 받고, 이자가 붙으며 잔고가 자란다.
    /// @dev 첫 예치이고 LTV > 0 인 자산이면 자동으로 담보로 지정된다.
    function supply(address asset, uint256 amount) external onlyOwner {
        _supply(asset, amount);
    }

    /// @notice 예치금을 인출한다. type(uint256).max 이면 전액.
    /// @dev 부채가 있으면 인출 후에도 HF ≥ 1 이어야 한다. 그렇지 않으면 revert.
    function withdraw(address asset, uint256 amount) external onlyOwner returns (uint256 withdrawn) {
        withdrawn = POOL.withdraw(asset, amount, address(this));
    }

    /*//////////////////////////////////////////////////////////////
                          2. 대출 / 상환
    //////////////////////////////////////////////////////////////*/

    /// @notice 변동금리로 빌린다. 한도 = 담보가치 × LTV - 기존 부채.
    function borrow(address asset, uint256 amount) external onlyOwner {
        POOL.borrow(asset, amount, VARIABLE_RATE, 0, address(this));
    }

    /// @notice 부채를 갚는다. type(uint256).max 이면 이자를 포함한 전액.
    function repay(address asset, uint256 amount) external onlyOwner returns (uint256 repaid) {
        _safeApprove(asset, address(POOL), type(uint256).max);
        repaid = POOL.repay(asset, amount, VARIABLE_RATE, address(this));
    }

    /// @notice 이 계약의 현재 부채 (이자 포함, 토큰 단위).
    function debtOf(address asset) public view returns (uint256) {
        (,, address variableDebtToken) = DATA.getReserveTokensAddresses(asset);
        return _erc20BalanceOf(variableDebtToken, address(this));
    }

    /// @notice 이 계약의 현재 예치금 (이자 포함, 토큰 단위).
    function suppliedOf(address asset) public view returns (uint256) {
        (address aToken,,) = DATA.getReserveTokensAddresses(asset);
        return _erc20BalanceOf(aToken, address(this));
    }

    /*//////////////////////////////////////////////////////////////
                          3. 건강도 (Health Factor)
    //////////////////////////////////////////////////////////////*/

    function accountData() public view returns (AccountData memory d) {
        (d.totalCollateralBase, d.totalDebtBase, d.availableBorrowsBase, d.liquidationThreshold, d.ltv, d.healthFactor)
        = POOL.getUserAccountData(address(this));
    }

    function healthFactor() external view returns (uint256) {
        return accountData().healthFactor;
    }

    /// @notice Aave 가 돌려준 값이 아니라 공식으로 직접 계산한 HF.
    /// @dev HF = 총담보 × 가중평균 청산기준 / 총부채
    ///         = Σ(담보_i × LT_i) / Σ 부채_j
    ///      부채가 없으면 무한대(type(uint256).max).
    function computeHealthFactor() external view returns (uint256) {
        AccountData memory d = accountData();
        if (d.totalDebtBase == 0) return type(uint256).max;
        return d.totalCollateralBase * d.liquidationThreshold * 1e18 / (d.totalDebtBase * BPS);
    }

    /*//////////////////////////////////////////////////////////////
                          4. 이용률 (Utilization)
    //////////////////////////////////////////////////////////////*/

    /// @notice 자산의 이용률 (bps). U = 총부채 / 총예치.
    /// @dev 금리 모델은 U 에 따라 금리를 정한다. 최적 이용률(예: 90%)을 넘으면
    ///      기울기가 급해져 금리가 빠르게 오르고, 이것이 예치를 끌어들이고 대출을 억제한다.
    function utilizationBps(address asset) public view returns (uint256) {
        (,, uint256 totalAToken, uint256 totalStableDebt, uint256 totalVariableDebt,,,,,,,) =
            DATA.getReserveData(asset);
        if (totalAToken == 0) return 0;
        return (totalStableDebt + totalVariableDebt) * BPS / totalAToken;
    }

    /// @notice 변동 대출금리(연, ray)와 예치금리(연, ray).
    function rates(address asset) external view returns (uint256 variableBorrowRate, uint256 liquidityRate) {
        (,,,,, liquidityRate, variableBorrowRate,,,,,) = DATA.getReserveData(asset);
    }

    /*//////////////////////////////////////////////////////////////
                              5. 레버리지
    //////////////////////////////////////////////////////////////*/

    /// @notice WETH 롱 레버리지 루프.
    /// @dev 한 바퀴:
    ///        ① 남은 대출 한도의 borrowBps 만큼 USDC 를 빌린다
    ///        ② USDC 를 Uniswap V3 에서 WETH 로 바꾼다
    ///        ③ 그 WETH 를 다시 담보로 넣는다
    ///      이론상 상한은 1 / (1 - LTV). LTV 81% 면 약 5.26배.
    function leverageLoop(uint256 initialWeth, uint256 loops, uint256 borrowBps)
        external
        onlyOwner
        returns (uint256 totalWethSupplied, uint256 totalUsdcBorrowed)
    {
        _supply(Tokens.WETH, initialWeth);
        totalWethSupplied = initialWeth;

        for (uint256 i = 0; i < loops; i++) {
            uint256 usdcToBorrow = _usdcFromBase(accountData().availableBorrowsBase * borrowBps / BPS);
            if (usdcToBorrow == 0) break;

            POOL.borrow(Tokens.USDC, usdcToBorrow, VARIABLE_RATE, 0, address(this));
            uint256 wethOut = _swapExactIn(Tokens.USDC, Tokens.WETH, usdcToBorrow);
            _supply(Tokens.WETH, wethOut);

            totalUsdcBorrowed += usdcToBorrow;
            totalWethSupplied += wethOut;
        }
    }

    /// @notice 레버리지 배수 (1e18 = 1배). 총담보 / 순자산.
    function leverage() external view returns (uint256) {
        AccountData memory d = accountData();
        uint256 equity = d.totalCollateralBase - d.totalDebtBase;
        return d.totalCollateralBase * 1e18 / equity;
    }

    /// @notice 순자산 = 총담보 - 총부채 (USD, 8자리).
    function equityBase() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalCollateralBase - d.totalDebtBase;
    }

    /*//////////////////////////////////////////////////////////////
                               6. 청산
    //////////////////////////////////////////////////////////////*/

    /// @notice HF < 1 인 user 의 부채를 대신 갚고 담보를 받는다.
    /// @dev 청산자가 받는 담보 = 갚은 부채가치 × (1 + 청산 보너스) / 담보가격
    ///      보너스의 일부는 프로토콜 몫(liquidationProtocolFee)으로 빠진다.
    ///      debtToCover = type(uint256).max 이면 허용되는 최대치(close factor)만큼 갚는다.
    ///        - HF 가 0.95 이상이면 부채의 50%까지
    ///        - 0.95 미만이거나 포지션이 작으면 100%까지
    function liquidate(address collateralAsset, address debtAsset, address user, uint256 debtToCover)
        external
        onlyOwner
        returns (uint256 collateralReceived, uint256 debtRepaid)
    {
        _safeApprove(debtAsset, address(POOL), type(uint256).max);

        uint256 collBefore = _balanceOf(collateralAsset);
        uint256 debtBefore = _balanceOf(debtAsset);

        POOL.liquidationCall(collateralAsset, debtAsset, user, debtToCover, false);

        collateralReceived = _balanceOf(collateralAsset) - collBefore;
        debtRepaid = debtBefore - _balanceOf(debtAsset);
    }

    /*//////////////////////////////////////////////////////////////
                             7. 플래시론
    //////////////////////////////////////////////////////////////*/

    /// @notice amount 를 빌렸다가 같은 트랜잭션에서 원금 + 0.05% 를 갚는다.
    /// @dev 수수료는 계약이 미리 들고 있는 잔고에서 나간다.
    function flashLoan(address asset, uint256 amount) external onlyOwner returns (uint256 premium) {
        _flashActive = true;
        POOL.flashLoanSimple(address(this), asset, amount, "", 0);
        _flashActive = false;
        premium = lastFlashPremium;
    }

    /// @notice 자기 자금 없이 user 의 포지션을 청산한다 (flashLoanSimple 로 debtAsset 을 빌려 상환).
    /// @dev 흐름: ① debtAsset 플래시론 → ② liquidationCall 로 부채 상환하고 담보 수령
    ///           → ③ 담보를 Uniswap V3 로 debtAsset 으로 매도 → ④ 원금+수수료 상환, 남은 debtAsset 이 이익.
    ///      스왑 최소 수령량으로 이익을 강제하므로, minProfit 에 못 미치면 전체가 되돌려진다.
    /// @param collatToDebtFee 담보→부채 매도에 쓸 Uniswap V3 풀 수수료 티어(예: 500).
    /// @param minProfit       이보다 적게 남으면 revert (debtAsset 단위).
    function flashLiquidate(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        uint24 collatToDebtFee,
        uint256 minProfit
    ) external onlyOwner returns (uint256 profit) {
        _liqCollateral = collateralAsset;
        _liqFee = collatToDebtFee;

        uint256 before = _balanceOf(debtAsset);
        _flashActive = true;
        POOL.flashLoanSimple(
            address(this),
            debtAsset,
            debtToCover,
            abi.encode(FlashCallbackData({action: FlashAction.LIQUIDATE, primary: minProfit, target: user})),
            0
        );
        _flashActive = false;

        profit = _balanceOf(debtAsset) - before;
        lastFlashProfit = profit;
        if (profit > 0) _safeTransfer(debtAsset, owner, profit);
    }

    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this) || !_flashActive) revert FlashNotActive();

        lastFlashBalanceDuring = _balanceOf(asset);
        lastFlashPremium = premium;

        // 빌린 자산으로 할 일: params 가 비어있지 않으면 action 에 따라 분기한다.
        if (params.length != 0) {
            FlashCallbackData memory d = abi.decode(params, (FlashCallbackData));
            if (d.action == FlashAction.LIQUIDATE) {
                _runFlashLiquidate(asset, amount, premium, d.target, d.primary);
            }
        }

        // Pool 이 콜백 직후 amount + premium 을 transferFrom 으로 가져간다.
        _safeApprove(asset, address(POOL), amount + premium);
        return true;
    }

    /// @dev executeOperation 안에서 호출. debtAsset=asset. 담보를 팔아 상환액+이익을 만든다.
    function _runFlashLiquidate(address debtAsset, uint256 amount, uint256 premium, address user, uint256 minProfit)
        internal
    {
        uint256 owed = amount + premium;

        // ② 청산: 부채를 대신 갚고 담보를 받는다. close factor 로 실제 상환액이 amount 보다 작을 수 있다.
        _safeApprove(debtAsset, address(POOL), amount);
        uint256 debtBefore = _balanceOf(debtAsset);
        POOL.liquidationCall(_liqCollateral, debtAsset, user, amount, false);
        lastDebtRepaid = debtBefore - _balanceOf(debtAsset);
        lastCollateralSeized = _balanceOf(_liqCollateral);

        // ③ 담보를 debtAsset 으로 매도. 최소 수령량이 이익을 보장한다.
        //    쓰지 못한 플래시론분(amount - lastDebtRepaid)은 그대로 남아 상환에 보태진다.
        uint256 minOut = owed + minProfit - (amount - lastDebtRepaid);
        _swapV3ExactIn(_liqCollateral, debtAsset, _liqFee, lastCollateralSeized, minOut);

        if (_balanceOf(debtAsset) < owed + minProfit) revert NotProfitable();
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _supply(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.supply(asset, amount, address(this), 0);
    }

    /// @dev USD(8자리) 금액을 USDC(6자리) 수량으로 바꾼다. 오라클의 USDC 가격(≈ 1e8)으로 나눈다.
    function _usdcFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e6 / ORACLE.getAssetPrice(Tokens.USDC);
    }

    /// @dev 레버리지 루프용 single-hop 스왑. 공유 믹스인에 위임한다(minOut=0 은 데모 단순화).
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256) {
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, 0);
    }

    function _erc20BalanceOf(address token, address account) internal view returns (uint256 bal) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", account));
        if (ok && data.length >= 32) bal = abi.decode(data, (uint256));
    }
}
