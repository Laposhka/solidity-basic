// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DeFiBase, IERC20, IWETH} from "../common/DeFiBase.sol";
import {FlashCallbackData, FlashAction} from "../common/FlashCallback.sol";
import {IAaveV3Pool, IAaveV3DataProvider, IAaveOracle, IFlashLoanSimpleReceiver} from "../interfaces/IAave.sol";

/// @title AaveV3Leverage
/// @notice 초기자금(ETH)으로 Aave V3 에서 WETH 3배 레버리지 포지션을 만든다.
///
///         3배 = 담보가 자기자금의 3배.  2 ETH 로 시작하면
///           담보 6 WETH,  부채 4 WETH,  순자산 2 WETH  →  6 / 2 = 3배
///
///         두 가지 방법을 제공한다.
///           1. openLeverageWithFlash — 플래시론으로 4 WETH 를 먼저 빌려 한 번에 6 WETH 를 담보로 넣는다.
///           2. openLeverageWithLoop  — "빌리기 → 다시 담보로 넣기" 를 여러 번 반복해 6 WETH 까지 키운다.
///
/// @dev 담보와 부채가 모두 WETH 이므로 ETH 가격이 움직여도 건강도(HF)는 변하지 않는다.
///        HF = 담보 × 청산기준(84%) / 부채 = 6 × 0.84 / 4 = 1.26
///      HF 를 낮추는 것은 가격이 아니라 시간이 지나며 부채에 붙는 이자다.
///      WETH 의 LTV 가 81% 이므로 이론상 최대 레버리지는 1 / (1 - 0.81) ≈ 5.26배이고, 3배는 그 안에 있다.
contract AaveV3Leverage is DeFiBase, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IAaveOracle public constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    uint256 public constant VARIABLE_RATE = 2;

    uint256 public constant TARGET_MULTIPLE = 3;

    uint256 public constant LOOP_BORROW_BPS = 9_500;

    error ZeroAmount();
    error ZeroLoops();
    error NotPool();
    error FlashNotActive();
    error NotEnoughCollateral();
    error NotHealthy();
    error LeverageNotReached();

    struct AccountData {
        uint256 totalCollateralBase; // USD, 8자리
        uint256 totalDebtBase; //       USD, 8자리
        uint256 availableBorrowsBase; // 지금 더 빌릴 수 있는 한도
        uint256 liquidationThreshold; // 가중평균 청산기준 (bps)
        uint256 ltv; //                 가중평균 LTV (bps)
        uint256 healthFactor; //        1e18 = 1.0
    }

    // 공유 FlashCallbackData 사용: 이 예제는 열기만 하므로 action=OPEN, primary=minHealthFactor.

    /*//////////////////////////////////////////////////////////////
                    1. 플래시론으로 한 번에 3배 만들기
    //////////////////////////////////////////////////////////////*/

    function openLeverageWithFlash(uint256 minHealthFactor) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();

        uint256 amount = msg.value;
        IWETH(WETH).deposit{value: amount}();

        // 담보를 자기자금의 3배로 만들려면 자기자금의 2배를 더 빌려와야 한다.
        uint256 flashAmount = amount * (TARGET_MULTIPLE - 1);

        bytes memory data =
            abi.encode(FlashCallbackData({action: FlashAction.OPEN, primary: minHealthFactor, target: address(0)}));
        POOL.flashLoanSimple(address(this), WETH, flashAmount, data, 0);
    }

    /// @dev Aave Pool 이 플래시론 금액을 보낸 직후 호출한다.
    ///      함수가 끝나면 Pool 이 amount + premium 을 transferFrom 으로 가져간다.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        // 아무나 이 함수를 부르거나, 남이 시작한 플래시론의 수신자로 우리를 지정하지 못하게 막는다.
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();

        // ③ 자기자금 + 빌린 돈 = 보유 WETH 전부를 담보로 넣는다.
        _supply(WETH, IERC20(WETH).balanceOf(address(this)));

        // ④ 플래시론을 갚을 만큼 WETH 를 Aave 에서 빌린다.
        uint256 repayAmount = amount + premium;
        if (_wethFromBase(accountData().availableBorrowsBase) < repayAmount) revert NotEnoughCollateral();
        POOL.borrow(WETH, repayAmount, VARIABLE_RATE, 0, address(this));

        // ⑤ Pool 이 상환액을 가져가도록 승인한다.
        _safeApprove(asset, address(POOL), repayAmount);

        // 최종 HF 가 사용자가 정한 하한보다 낮으면 전부 되돌린다.
        FlashCallbackData memory decoded = abi.decode(data, (FlashCallbackData));
        if (accountData().healthFactor < decoded.primary) revert NotHealthy();

        return true;
    }

    /*//////////////////////////////////////////////////////////////
                    2. 루프로 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice "빌리기 → 다시 담보로 넣기" 를 반복해 담보를 보낸 ETH 의 3배로 만든다.
    /// @dev 한 바퀴마다 남은 대출 한도의 95% 를 빌린다. 목표를 넘으면 모자란 만큼만 빌린다.
    ///      2 ETH, LTV 81% 기준 담보: 2 → 3.54 → 4.80 → 5.83 → 6.00 (4바퀴)
    ///      maxLoops 안에 3배에 닿지 못하면 LeverageNotReached 로 전부 되돌린다.
    function openLeverageWithLoop(uint256 minHealthFactor, uint256 maxLoops) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();
        if (maxLoops == 0) revert ZeroLoops();

        uint256 amount = msg.value;
        IWETH(WETH).deposit{value: amount}();
        _supply(WETH, amount);

        uint256 totalAmount = amount; // 지금까지 담보로 넣은 WETH
        uint256 targetAmount = amount * TARGET_MULTIPLE;

        for (uint256 i = 0; i < maxLoops; ++i) {
            if (totalAmount >= targetAmount) break;

            uint256 borrowAmount = _wethFromBase(accountData().availableBorrowsBase) * LOOP_BORROW_BPS / 10_000;
            if (totalAmount + borrowAmount > targetAmount) {
                borrowAmount = targetAmount - totalAmount;
            }

            POOL.borrow(WETH, borrowAmount, VARIABLE_RATE, 0, address(this));
            _supply(WETH, borrowAmount);
            totalAmount += borrowAmount;
        }

        if (totalAmount < targetAmount) revert LeverageNotReached();
        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    /// @notice 현재 포지션.
    /// @return aWethBal       담보로 들어간 WETH (aToken 잔고, 이자 포함)
    /// @return debtWethBal    빌린 WETH (변동금리 부채토큰 잔고, 이자 포함)
    /// @return collateralBase 담보 가치 (USD, 8자리)
    /// @return debtBase       부채 가치 (USD, 8자리)
    /// @return healthFactor   건강도 (1e18 = 1.0)
    function position()
        external
        view
        returns (uint256 aWethBal, uint256 debtWethBal, uint256 collateralBase, uint256 debtBase, uint256 healthFactor)
    {
        // 오라클로 다시 환산하지 않고 aToken / 부채토큰의 실제 잔고를 읽는다.
        (address aWeth,, address variableDebtWeth) = DATA.getReserveTokensAddresses(WETH);
        aWethBal = IERC20(aWeth).balanceOf(address(this));
        debtWethBal = IERC20(variableDebtWeth).balanceOf(address(this));

        (collateralBase, debtBase,,,, healthFactor) = POOL.getUserAccountData(address(this));
    }

    function accountData() public view returns (AccountData memory d) {
        (d.totalCollateralBase, d.totalDebtBase, d.availableBorrowsBase, d.liquidationThreshold, d.ltv, d.healthFactor)
        = POOL.getUserAccountData(address(this));
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _supply(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.supply(asset, amount, address(this), 0);
    }

    /// @dev USD(8자리) 금액을 WETH 수량(18자리)으로 바꾼다. 오라클의 WETH 가격(8자리)으로 나눈다.
    function _wethFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e18 / ORACLE.getAssetPrice(WETH);
    }
}
