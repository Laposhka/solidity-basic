// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DeFiBase, IERC20, IWETH} from "../../common/DeFiBase.sol";
import {FlashCallbackData, FlashAction} from "../../common/FlashCallback.sol";
import {IAaveV3Pool, IAaveV3DataProvider, IAaveOracle, IFlashLoanSimpleReceiver} from "../../interfaces/IAave.sol";

/// @title AaveV3LeverageAdvanced  (1단계)
/// @notice AaveV3Leverage 를 복사해 확장한 계약. 담보·부채가 모두 WETH 인 레버리지 포지션.
///
///         원본 기능
///           - openLeverageWithFlash : 플래시론으로 3배
///           - openLeverageWithLoop  : 루프로 3배
///         1단계 추가 기능
///           ① closePosition         : 플래시론으로 부채를 갚고 담보를 모두 꺼내 ETH 로 돌려준다
///           ② openExactLeverage     : 플래시론 수수료까지 감안해 "정확히" N배를 만든다
///           ③ rates / netAprBps     : 예치·대출 금리로 레버리지 포지션의 연 수익률을 계산한다
///
/// @dev 담보와 부채가 같은 WETH 라 ETH 가격은 건강도(HF)에 영향을 주지 않는다.
///      손익을 만드는 것은 가격이 아니라 예치금리와 대출금리의 차이(carry)다.
contract AaveV3LeverageAdvanced is DeFiBase, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IAaveOracle public constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    uint256 public constant VARIABLE_RATE = 2;
    uint256 public constant TARGET_MULTIPLE = 3;
    uint256 public constant LOOP_BORROW_BPS = 9_500;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant BPS = 10_000;

    error ZeroAmount();
    error ZeroLoops();
    error NotPool();
    error FlashNotActive();
    error NotEnoughCollateral();
    error NotHealthy();
    error LeverageNotReached();
    error LeverageTooLow();
    error LeverageTooHigh(uint256 requested, uint256 maximum);
    error NotWeth();
    error EthTransferFailed();

    event PositionClosed(uint256 debtRepaid, uint256 collateralWithdrawn, uint256 ethReturned);

    struct AccountData {
        uint256 totalCollateralBase; // USD, 8자리
        uint256 totalDebtBase; //       USD, 8자리
        uint256 availableBorrowsBase; // 지금 더 빌릴 수 있는 한도
        uint256 liquidationThreshold; // 가중평균 청산기준 (bps)
        uint256 ltv; //                 가중평균 LTV (bps)
        uint256 healthFactor; //        1e18 = 1.0
    }


    /// @dev WETH.withdraw 로 ETH 를 돌려받을 때만 받는다. 엉뚱한 ETH 입금은 거부한다.
    receive() external payable {
        if (msg.sender != WETH) revert NotWeth();
    }

    /*//////////////////////////////////////////////////////////////
                    원본: 플래시론으로 3배 / 루프로 3배
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 의 3배를 담보로 하는 포지션 (플래시론 수수료만큼 3배보다 약간 높다).
    function openLeverageWithFlash(uint256 minHealthFactor) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();

        IWETH(WETH).deposit{value: msg.value}();
        _flash(msg.value * (TARGET_MULTIPLE - 1), FlashAction.OPEN, minHealthFactor);
    }

    /// @notice "빌리기 → 다시 담보로 넣기" 를 반복해 담보를 보낸 ETH 의 3배로 만든다.
    function openLeverageWithLoop(uint256 minHealthFactor, uint256 maxLoops) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();
        if (maxLoops == 0) revert ZeroLoops();

        uint256 amount = msg.value;
        IWETH(WETH).deposit{value: amount}();
        _supply(WETH, amount);

        uint256 totalAmount = amount;
        uint256 targetAmount = amount * TARGET_MULTIPLE;

        for (uint256 i = 0; i < maxLoops; ++i) {
            if (totalAmount >= targetAmount) break;

            uint256 borrowAmount = _wethFromBase(accountData().availableBorrowsBase) * LOOP_BORROW_BPS / BPS;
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
                    ② 정확히 N배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice 플래시론 수수료를 감안해 레버리지가 정확히 targetLeverage 가 되게 연다.
    /// @param targetLeverage 목표 배수 (1e18 = 1배). 예: 3e18 = 3배
    /// @dev 자기자금 E, 플래시 금액 F, 수수료율 p 이면
    ///        담보 = E + F,   부채 = F·(1 + p),   순자산 = E - F·p
    ///        N = (E + F) / (E - F·p)   →   F = E·(N - 1) / (1 + N·p)
    ///      F = E·(N - 1) 로 빌리면(원본 방식) 수수료만큼 순자산이 줄어 N 보다 조금 커진다.
    function openExactLeverage(uint256 targetLeverage, uint256 minHealthFactor) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();
        if (targetLeverage <= WAD) revert LeverageTooLow();

        uint256 maximum = maxLeverage();
        if (targetLeverage > maximum) revert LeverageTooHigh(targetLeverage, maximum);

        IWETH(WETH).deposit{value: msg.value}();
        _flash(flashAmountFor(msg.value, targetLeverage), FlashAction.OPEN, minHealthFactor);
    }

    /// @notice 자기자금 equity 로 targetLeverage 배를 만들 때 필요한 플래시론 금액.
    function flashAmountFor(uint256 equity, uint256 targetLeverage) public view returns (uint256) {
        uint256 premiumBps = POOL.FLASHLOAN_PREMIUM_TOTAL();
        // F = E·(N - 1) / (1 + N·p),  분자·분모에 BPS·WAD 를 곱해 정수로 계산한다.
        return equity * (targetLeverage - WAD) * BPS / (BPS * WAD + targetLeverage * premiumBps);
    }

    /// @notice 이론상 최대 레버리지 = 1 / (1 - LTV).  WETH LTV 81% 면 약 5.26배.
    /// @dev 부채 / 담보 ≤ LTV 여야 빌릴 수 있다. N 배일 때 부채 / 담보 = (N - 1) / N 이므로
    ///      (N - 1) / N ≤ LTV  →  N ≤ 1 / (1 - LTV)
    function maxLeverage() public view virtual returns (uint256) {
        (, uint256 ltv,,,,,,,,) = DATA.getReserveConfigurationData(WETH);
        return WAD * BPS / (BPS - ltv);
    }

    /*//////////////////////////////////////////////////////////////
                    ① 포지션 닫기
    //////////////////////////////////////////////////////////////*/

    /// @notice 부채를 모두 갚고 담보를 모두 꺼내 남은 금액을 ETH 로 소유자에게 보낸다.
    /// @dev 흐름 (열기의 역순)
    ///        ① 부채만큼 WETH 를 플래시론으로 빌린다
    ///        ② 그 WETH 로 Aave 부채를 전액 상환한다         → 부채 0
    ///        ③ 담보 WETH 를 전부 인출한다                  → 담보 0
    ///        ④ Pool 이 플래시론 원금 + 수수료를 가져간다
    ///        ⑤ 남은 WETH = 순자산 - 수수료 → ETH 로 바꿔 소유자에게
    function closePosition() external returns (uint256 ethReturned) {
        if (msg.sender != owner) revert NotOwner();

        uint256 debt = debtWeth();
        if (debt > 0) {
            _flash(debt, FlashAction.CLOSE, 0);
        } else if (collateralWeth() > 0) {
            POOL.withdraw(WETH, type(uint256).max, address(this));
        }

        ethReturned = IERC20(WETH).balanceOf(address(this));
        IWETH(WETH).withdraw(ethReturned);
        (bool ok,) = owner.call{value: ethReturned}("");
        if (!ok) revert EthTransferFailed();

        emit PositionClosed(debt, 0, ethReturned);
    }

    /*//////////////////////////////////////////////////////////////
                    플래시론 콜백 (열기 / 닫기 공용)
    //////////////////////////////////////////////////////////////*/

    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();

        FlashCallbackData memory decoded = abi.decode(data, (FlashCallbackData));
        uint256 repayAmount = amount + premium;

        if (decoded.action == FlashAction.OPEN) {
            _onOpen(repayAmount, decoded.primary);
        } else {
            _onClose(amount);
        }

        // Pool 이 콜백 직후 원금 + 수수료를 transferFrom 으로 가져간다.
        _safeApprove(asset, address(POOL), repayAmount);
        return true;
    }

    /// @dev 보유 WETH 전부를 담보로 넣고, 플래시론 상환액만큼 빌린다.
    function _onOpen(uint256 repayAmount, uint256 minHealthFactor) internal {
        _supply(WETH, IERC20(WETH).balanceOf(address(this)));

        if (_wethFromBase(accountData().availableBorrowsBase) < repayAmount) revert NotEnoughCollateral();
        POOL.borrow(WETH, repayAmount, VARIABLE_RATE, 0, address(this));

        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
    }

    /// @dev 빌린 WETH 로 부채를 전액 갚고, 담보를 전부 꺼낸다.
    function _onClose(uint256 amount) internal {
        _safeApprove(WETH, address(POOL), amount);
        POOL.repay(WETH, type(uint256).max, VARIABLE_RATE, address(this));
        POOL.withdraw(WETH, type(uint256).max, address(this));
    }

    /*//////////////////////////////////////////////////////////////
                    ③ 금리와 순수익률 (carry)
    //////////////////////////////////////////////////////////////*/

    /// @notice WETH 의 현재 예치금리와 변동 대출금리 (연, ray = 1e27).
    function rates() public view returns (uint256 supplyRate, uint256 borrowRate) {
        (,,,,, supplyRate, borrowRate,,,,,) = DATA.getReserveData(WETH);
    }

    /// @notice 레버리지 N 배일 때 순자산 기준 연 수익률 (bps, 음수 가능).
    /// @dev 자기자금 1 로 N 배를 만들면 담보 N 에 예치이자, 부채 N-1 에 대출이자가 붙는다.
    ///        순수익률 = N·예치금리 - (N - 1)·대출금리
    ///      대출금리가 예치금리보다 높으면 레버리지를 키울수록 손해가 커진다.
    function netAprBps(uint256 leverageWad) public view returns (int256) {
        (uint256 s, uint256 b) = rates();
        int256 earned = int256(leverageWad * s / WAD);
        int256 paid = int256((leverageWad - WAD) * b / WAD);
        return (earned - paid) * int256(BPS) / int256(RAY);
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    function position()
        external
        view
        returns (uint256 aWethBal, uint256 debtWethBal, uint256 collateralBase, uint256 debtBase, uint256 healthFactor)
    {
        aWethBal = collateralWeth();
        debtWethBal = debtWeth();
        (collateralBase, debtBase,,,, healthFactor) = POOL.getUserAccountData(address(this));
    }

    /// @notice 담보로 들어간 WETH (aToken 잔고, 이자 포함).
    function collateralWeth() public view returns (uint256) {
        (address aWeth,,) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(aWeth).balanceOf(address(this));
    }

    /// @notice 빌린 WETH (변동금리 부채토큰 잔고, 이자 포함).
    function debtWeth() public view returns (uint256) {
        (,, address variableDebtWeth) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(variableDebtWeth).balanceOf(address(this));
    }

    /// @notice 순자산 (WETH) = 담보 - 부채.
    function equityWeth() public view returns (uint256) {
        return collateralWeth() - debtWeth();
    }

    /// @notice 현재 레버리지 (1e18 = 1배) = 담보 / 순자산.
    function leverage() external view returns (uint256) {
        return collateralWeth() * WAD / equityWeth();
    }

    function accountData() public view returns (AccountData memory d) {
        (d.totalCollateralBase, d.totalDebtBase, d.availableBorrowsBase, d.liquidationThreshold, d.ltv, d.healthFactor)
        = POOL.getUserAccountData(address(this));
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _flash(uint256 amount, FlashAction action, uint256 minHealthFactor) internal {
        bytes memory data =
            abi.encode(FlashCallbackData({action: action, primary: minHealthFactor, target: address(0)}));
        POOL.flashLoanSimple(address(this), WETH, amount, data, 0);
    }

    function _supply(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.supply(asset, amount, address(this), 0);
    }

    /// @dev USD(8자리) 금액을 WETH 수량(18자리)으로 바꾼다.
    function _wethFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e18 / ORACLE.getAssetPrice(WETH);
    }
}
