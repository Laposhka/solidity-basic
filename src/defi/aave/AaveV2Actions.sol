// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Tokens} from "../common/DeFiBase.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {
    IAaveV2LendingPool,
    IAaveV2DataProvider,
    IAaveOracle,
    IAaveV2FlashLoanReceiver
} from "../interfaces/IAave.sol";

/// @title AaveV2Actions
/// @notice 메인넷 Aave V2 LendingPool 과 상호작용하는 예제.
///
///         1. 예치 / 인출   — deposit / withdraw  (V3 의 supply 가 V2 에서는 deposit)
///         2. 대출 / 상환   — borrow / repay
///         3. 건강도(HF)    — V3 와 같은 공식, 단위만 ETH
///         4. 이용률(U)     — 총부채 / (가용유동성 + 총부채)
///         5. 레버리지      — 담보 → 대출 → 스왑 → 재담보
///         6. 청산
///         7. 플래시론     — 여러 자산을 한 번에, mode 로 "갚기" 또는 "부채로 남기기" 선택
///
/// @dev V3 와 가장 큰 차이는 "가격 단위" 이다.
///      - V2 오라클은 모든 자산 가격을 ETH(wei) 로 돌려준다. WETH 는 항상 1e18.
///      - 계정 합계(totalCollateralETH 등)도 ETH 단위다.
///      - 그래서 "ETH 가격이 떨어진다" 는 V2 에서 "USDC 의 ETH 표시 가격이 오른다" 로 나타난다.
///
///      주의: 메인넷 V2 는 단계적 폐지 중이라 포크 블록 기준 WETH/USDC 가 동결(frozen)되어 있고
///      신규 대출도 막혀 있다. 테스트는 거버넌스(poolAdmin) 권한으로 동결을 풀고 진행한다.
contract AaveV2Actions is UniswapSwaps, IAaveV2FlashLoanReceiver {
    IAaveV2LendingPool public constant POOL =
        IAaveV2LendingPool(0x7d2768dE32b0b80b7a3454c06BdAc94A69DDc7A9);
    IAaveV2DataProvider public constant DATA =
        IAaveV2DataProvider(0x057835Ad21a177dbdd3090bB1CAE03EaCF78Fc6d);
    IAaveOracle public constant ORACLE = IAaveOracle(0xA50ba011c48153De246E5192C8f9258A2ba79Ca9);

    /// @dev 스왑 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500;

    uint256 public constant VARIABLE_RATE = 2;
    uint256 public constant BPS = 10_000;

    /// @dev 플래시론 mode. 0 = 원금 + 수수료 상환,  2 = 변동금리 부채로 남김 (VARIABLE_RATE 와 같은 값)
    uint256 public constant FLASH_REPAY = 0;

    bool private _flashActive;
    /// @notice 마지막 플래시론 콜백 안에서 본 잔고와 수수료 (테스트·학습용 기록)
    mapping(address asset => uint256) public lastFlashBalanceDuring;
    mapping(address asset => uint256) public lastFlashPremium;

    /// @dev flash-청산 결과와 콜백이 참조하는 임시값. 호출 사이에만 유효하다.
    uint256 public lastFlashProfit;
    uint256 public lastDebtRepaid;
    uint256 public lastCollateralSeized;
    bool private _liqActive;
    address private _liqCollateral;
    address private _liqUser;
    uint24 private _liqFee;
    uint256 private _liqMinProfit;

    error NotPool();
    error FlashNotActive();
    error NotProfitable();

    event FlashLoaned(address indexed asset, uint256 amount, uint256 premium, uint256 mode);

    struct AccountData {
        uint256 totalCollateralETH; // wei
        uint256 totalDebtETH; //       wei
        uint256 availableBorrowsETH; // wei
        uint256 liquidationThreshold; // bps
        uint256 ltv; //                 bps
        uint256 healthFactor; //        1e18 = 1.0
    }

    /*//////////////////////////////////////////////////////////////
                          1. 예치 / 인출
    //////////////////////////////////////////////////////////////*/

    function deposit(address asset, uint256 amount) external onlyOwner {
        _deposit(asset, amount);
    }

    function withdraw(address asset, uint256 amount) external onlyOwner returns (uint256) {
        return POOL.withdraw(asset, amount, address(this));
    }

    /*//////////////////////////////////////////////////////////////
                          2. 대출 / 상환
    //////////////////////////////////////////////////////////////*/

    function borrow(address asset, uint256 amount) external onlyOwner {
        POOL.borrow(asset, amount, VARIABLE_RATE, 0, address(this));
    }

    function repay(address asset, uint256 amount) external onlyOwner returns (uint256) {
        _safeApprove(asset, address(POOL), type(uint256).max);
        return POOL.repay(asset, amount, VARIABLE_RATE, address(this));
    }

    function debtOf(address asset) public view returns (uint256) {
        (,, address variableDebtToken) = DATA.getReserveTokensAddresses(asset);
        return _erc20BalanceOf(variableDebtToken, address(this));
    }

    function suppliedOf(address asset) public view returns (uint256) {
        (address aToken,,) = DATA.getReserveTokensAddresses(asset);
        return _erc20BalanceOf(aToken, address(this));
    }

    /*//////////////////////////////////////////////////////////////
                          3. 건강도
    //////////////////////////////////////////////////////////////*/

    function accountData() public view returns (AccountData memory d) {
        (
            d.totalCollateralETH,
            d.totalDebtETH,
            d.availableBorrowsETH,
            d.liquidationThreshold,
            d.ltv,
            d.healthFactor
        ) = POOL.getUserAccountData(address(this));
    }

    function healthFactor() external view returns (uint256) {
        return accountData().healthFactor;
    }

    /// @notice HF = 총담보 × 가중평균 청산기준 / 총부채 (모두 ETH 단위).
    function computeHealthFactor() external view returns (uint256) {
        AccountData memory d = accountData();
        if (d.totalDebtETH == 0) return type(uint256).max;
        return d.totalCollateralETH * d.liquidationThreshold * 1e18 / (d.totalDebtETH * BPS);
    }

    /*//////////////////////////////////////////////////////////////
                          4. 이용률
    //////////////////////////////////////////////////////////////*/

    /// @notice U = 총부채 / (가용유동성 + 총부채), bps.
    /// @dev V2 데이터 조회는 aToken 총공급 대신 "가용유동성(availableLiquidity)" 을 돌려준다.
    ///      총예치 = 가용유동성 + 빌려나간 돈 이므로 분모를 이렇게 만든다.
    function utilizationBps(address asset) public view returns (uint256) {
        (uint256 available, uint256 stableDebt, uint256 variableDebt,,,,,,,) =
            DATA.getReserveData(asset);
        uint256 totalDebt = stableDebt + variableDebt;
        if (available + totalDebt == 0) return 0;
        return totalDebt * BPS / (available + totalDebt);
    }

    function rates(address asset)
        external
        view
        returns (uint256 variableBorrowRate, uint256 liquidityRate)
    {
        (,,, liquidityRate, variableBorrowRate,,,,,) = DATA.getReserveData(asset);
    }

    /*//////////////////////////////////////////////////////////////
                              5. 레버리지
    //////////////////////////////////////////////////////////////*/

    /// @notice WETH 롱 레버리지 루프. 구조는 V3 와 같고 한도 계산만 ETH 단위로 한다.
    function leverageLoop(uint256 initialWeth, uint256 loops, uint256 borrowBps)
        external
        onlyOwner
        returns (uint256 totalWethSupplied, uint256 totalUsdcBorrowed)
    {
        _deposit(Tokens.WETH, initialWeth);
        totalWethSupplied = initialWeth;

        for (uint256 i = 0; i < loops; i++) {
            uint256 usdcToBorrow = _usdcFromEth(accountData().availableBorrowsETH * borrowBps / BPS);
            if (usdcToBorrow == 0) break;

            POOL.borrow(Tokens.USDC, usdcToBorrow, VARIABLE_RATE, 0, address(this));
            uint256 wethOut = _swapExactIn(Tokens.USDC, Tokens.WETH, usdcToBorrow);
            _deposit(Tokens.WETH, wethOut);

            totalUsdcBorrowed += usdcToBorrow;
            totalWethSupplied += wethOut;
        }
    }

    function leverage() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalCollateralETH * 1e18 / (d.totalCollateralETH - d.totalDebtETH);
    }

    function equityETH() external view returns (uint256) {
        AccountData memory d = accountData();
        return d.totalCollateralETH - d.totalDebtETH;
    }

    /*//////////////////////////////////////////////////////////////
                               6. 청산
    //////////////////////////////////////////////////////////////*/

    /// @dev 원래 V2 사양의 close factor 는 고정 50% 이다. 그러나 포크 블록의 메인넷 V2 는
    ///      폐지 과정에서 동작이 바뀌어 부채 전액(100%)을 한 번에 청산할 수 있다 — 테스트로 확인한 사실.
    ///      type(uint256).max 를 주면 프로토콜이 허용하는 최대치만큼 갚는다.
    function liquidate(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover
    ) external onlyOwner returns (uint256 collateralReceived, uint256 debtRepaid) {
        _safeApprove(debtAsset, address(POOL), type(uint256).max);

        uint256 collBefore = _balanceOf(collateralAsset);
        uint256 debtBefore = _balanceOf(debtAsset);

        POOL.liquidationCall(collateralAsset, debtAsset, user, debtToCover, false);

        collateralReceived = _balanceOf(collateralAsset) - collBefore;
        debtRepaid = debtBefore - _balanceOf(debtAsset);
    }

    /// @notice 자기 자금 없이 user 의 포지션을 청산한다 (V2 배열 flashLoan 으로 debtAsset 을 빌림).
    /// @dev V3 의 flashLiquidate 과 시그니처·흐름을 맞췄다. 차이는 V2 는 자산 배열 + mode 0 을 쓴다는 점뿐.
    ///      흐름: ① debtAsset 플래시론 → ② liquidationCall → ③ 담보를 debtAsset 으로 매도 → ④ 원금+수수료 상환, 남은 이익.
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
        _liqUser = user;
        _liqFee = collatToDebtFee;
        _liqMinProfit = minProfit;
        _liqActive = true;

        address[] memory assets = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        uint256[] memory modes = new uint256[](1);
        assets[0] = debtAsset;
        amounts[0] = debtToCover;
        modes[0] = FLASH_REPAY;

        uint256 before = _balanceOf(debtAsset);
        _flashActive = true;
        POOL.flashLoan(address(this), assets, amounts, modes, address(this), abi.encode(modes), 0);
        _flashActive = false;
        _liqActive = false;

        profit = _balanceOf(debtAsset) - before;
        lastFlashProfit = profit;
        if (profit > 0) _safeTransfer(debtAsset, owner, profit);
    }

    /// @dev executeOperation 안에서 호출. 담보를 팔아 상환액 + 이익을 만든다.
    function _runFlashLiquidate(address debtAsset, uint256 amount, uint256 premium) internal {
        uint256 owed = amount + premium;

        _safeApprove(debtAsset, address(POOL), amount);
        uint256 debtBefore = _balanceOf(debtAsset);
        POOL.liquidationCall(_liqCollateral, debtAsset, _liqUser, amount, false);
        lastDebtRepaid = debtBefore - _balanceOf(debtAsset);
        lastCollateralSeized = _balanceOf(_liqCollateral);

        // 쓰지 못한 플래시론분(amount - lastDebtRepaid)은 그대로 상환에 보태진다.
        uint256 minOut = owed + _liqMinProfit - (amount - lastDebtRepaid);
        _swapV3ExactIn(_liqCollateral, debtAsset, _liqFee, lastCollateralSeized, minOut);

        if (_balanceOf(debtAsset) < owed + _liqMinProfit) revert NotProfitable();
    }

    /*//////////////////////////////////////////////////////////////
                              7. 플래시론
    //////////////////////////////////////////////////////////////*/

    /// @notice 여러 자산을 한 번에 플래시로 빌린다.
    /// @param modes 자산마다 하나.
    ///        0 (FLASH_REPAY)   — 콜백이 끝나면 Pool 이 원금 + 수수료(0.09%)를 transferFrom 으로 가져간다.
    ///                            수수료만큼의 토큰을 계약이 미리 갖고 있어야 한다.
    ///        2 (VARIABLE_RATE) — 갚지 않고 그만큼 변동금리 부채가 생긴다. 수수료는 없지만 담보가 있어야 한다.
    ///                            "플래시론 + 대출" 을 한 번에 하는 셈이라 레버리지를 한 트랜잭션에 열 때 쓴다.
    /// @dev V3 와 다른 점
    ///      - V3 의 flashLoanSimple 은 자산 1개, V2 의 flashLoan 은 배열이다. (V3 에도 배열 버전 flashLoan 이 있다)
    ///      - 수수료: V2 0.09%, V3 0.05%.
    ///      - V2 는 플래시론 검사에서 동결(frozen) 여부를 보지 않는다. 동결된 자산도 mode 0 으로는 빌릴 수 있다.
    function flashLoan(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata modes
    ) external onlyOwner {
        _flashActive = true;
        POOL.flashLoan(address(this), assets, amounts, modes, address(this), abi.encode(modes), 0);
        _flashActive = false;
    }

    /// @notice amount 를 mode 0 으로 빌릴 때의 수수료. V2 는 내림한다: amount × 9 / 10000
    function flashFee(uint256 amount) public view returns (uint256) {
        return amount * POOL.FLASHLOAN_PREMIUM_TOTAL() / BPS;
    }

    /// @dev Pool 이 모든 자산을 보낸 직후 호출한다.
    ///      함수가 끝나면 Pool 이 mode 0 자산은 원금 + 수수료를 가져가고, mode 1·2 자산은 부채를 만든다.
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address initiator,
        bytes calldata params
    ) external override returns (bool) {
        // 아무나 부르거나, 남이 시작한 플래시론의 수신자로 우리를 지정하지 못하게 막는다.
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this) || !_flashActive) revert FlashNotActive();

        uint256[] memory modes = abi.decode(params, (uint256[]));

        for (uint256 i = 0; i < assets.length; i++) {
            lastFlashBalanceDuring[assets[i]] = _balanceOf(assets[i]);
            lastFlashPremium[assets[i]] = premiums[i];

            // ── 빌린 돈으로 할 일(차익거래, 청산, 담보 교체 등)은 여기에 들어간다 ──
            // flashLiquidate 로 시작했으면 첫 자산(debtAsset)으로 청산을 수행한다.
            if (_liqActive && i == 0) {
                _runFlashLiquidate(assets[0], amounts[0], premiums[0]);
            }

            // mode 0 만 상환을 승인한다. mode 2 자산은 계약에 남고 부채가 된다.
            if (modes[i] == FLASH_REPAY) {
                _safeApprove(assets[i], address(POOL), amounts[i] + premiums[i]);
            }

            emit FlashLoaned(
                assets[i], amounts[i], modes[i] == FLASH_REPAY ? premiums[i] : 0, modes[i]
            );
        }
        return true;
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _deposit(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.deposit(asset, amount, address(this), 0);
    }

    /// @dev ETH(wei) 금액을 USDC 수량으로. 오라클은 "USDC 1개 = 몇 wei" 를 돌려준다.
    function _usdcFromEth(uint256 amountEth) internal view returns (uint256) {
        return amountEth * 1e6 / ORACLE.getAssetPrice(Tokens.USDC);
    }

    /// @dev 레버리지 루프용 single-hop 스왑. 공유 믹스인에 위임한다(minOut=0 은 데모 단순화).
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256)
    {
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, 0);
    }

    function _erc20BalanceOf(address token, address account) internal view returns (uint256 bal) {
        (bool ok, bytes memory data) =
            token.staticcall(abi.encodeWithSignature("balanceOf(address)", account));
        if (ok && data.length >= 32) bal = abi.decode(data, (uint256));
    }
}
