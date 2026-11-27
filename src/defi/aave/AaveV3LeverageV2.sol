// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, IWETH} from "../common/DeFiBase.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {FlashCallbackData, FlashAction} from "../common/FlashCallback.sol";
import {IAaveV3Pool, IAaveV3DataProvider, IAaveOracle, IFlashLoanSimpleReceiver} from "../interfaces/IAave.sol";
import {IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
// [개선] 쓰지 않는 TickMath import 제거.
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title AaveV3LeverageV2
/// @notice WETH 를 담보로 넣고 USDC 를 빌려 WETH 를 더 사는 "ETH 3배 롱" 포지션.
/// @dev Advanced 버전(담보·부채 모두 WETH)과 달리 부채가 USDC 이므로
///      ETH 가격이 내려가면 HF 가 떨어진다. 열기·닫기 모두 Uniswap 스왑이 들어간다.
///
///      가격 기준
///        - 금액 계산(얼마를 빌리고 얼마를 팔지)과 스왑 보호(최소 수령액·최대 지불액)는 모두 Aave 오라클(Chainlink)을 쓴다.
///        - Uniswap slot0 가격은 같은 블록 안에서 조작할 수 있으므로 계산에 쓰지 않고 조회용으로만 남긴다.
///
///      주석 표시
///        [수정] 동작하지 않던 부분을 고친 곳
///        [개선] 동작은 하지만 best practice 에 맞게 다듬은 곳
contract AaveV3LeverageV2 is UniswapSwaps, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IAaveOracle public constant ORACLE = IAaveOracle(0x54586bE62E3c3580375aE3723C145253060Ca0C2);

    // uniswap v3 — 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    IUniswapV3Pool public constant UNI_V3_POOL = IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    uint24 public constant UNI_FEE = 500; // 0.05%  (Uniswap 수수료 단위: 1e6 = 100%)

    uint256 public constant VARIABLE_RATE = 2;
    uint256 public constant TARGET_MULTIPLE = 3;
    uint256 public constant LOOP_BORROW_BPS = 9_500;
    /// @dev 루프로 닫을 때 한 바퀴에 꺼내는 양 = "청산기준을 지키며 꺼낼 수 있는 담보" 의 95%.
    ///      100% 를 꺼내면 HF 가 정확히 1 이 되어 반올림 한 번에 Aave 가 인출을 거부할 수 있다.
    uint256 public constant LOOP_WITHDRAW_BPS = 9_500;

    // [수정] 스왑 허용 손실. 오라클 환산액보다 1% 넘게 불리하면 되돌린다. (기존: amountOutMinimum = 0)
    uint256 public constant MAX_SLIPPAGE_BPS = 100;

    // [개선] 숫자 리터럴 대신 이름 있는 상수.
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNI_FEE_DENOMINATOR = 1_000_000;

    // [개선] aWETH·USDC 부채토큰 주소는 바뀌지 않으므로 배포 때 한 번 읽어 immutable 로 저장한다.
    //        기존에는 함수마다 DATA.getReserveTokensAddresses 를 다시 불러 가스를 낭비하고 코드가 중복됐다.
    IERC20 public immutable A_WETH;
    IERC20 public immutable VARIABLE_DEBT_USDC;

    error ZeroAmount();
    error ZeroLoops();
    error NotPool();
    error FlashNotActive();
    error NotHealthy();
    error LeverageNotReached();
    // [수정] receive() 와 ETH 송금 실패용 에러.
    error NotWeth();
    error EthTransferFailed();
    // [개선] 플래시론 자산 확인용 에러. (쓰지 않던 NotEnoughCollateral 은 제거)
    error WrongAsset();
    // 루프로 닫기 전용 에러.
    error DebtNotRepaid(); //            maxLoops 안에 부채를 다 갚지 못함
    error NoWithdrawableCollateral(); // HF ≤ 1 이라 담보를 한 푼도 꺼낼 수 없음

    // [개선] 열기에도 이벤트를 남긴다. 오프체인에서 포지션 변화를 추적할 수 있다.
    /// @param amount 열 때 보낸 ETH (WETH 로 바꿔 담보에 넣은 양)
    event PositionOpened(uint256 amount, uint256 collateralWeth, uint256 debtUsdc);
    event PositionClosed(uint256 debtRepaid, uint256 collateralWithdrawn, uint256 ethReturned);

    struct AccountData {
        uint256 totalCollateralBase; // USD, 8자리
        uint256 totalDebtBase; //       USD, 8자리
        uint256 availableBorrowsBase; // 지금 더 빌릴 수 있는 한도
        uint256 liquidationThreshold; // 가중평균 청산기준 (bps)
        uint256 ltv; //                 가중평균 LTV (bps)
        uint256 healthFactor; //        1e18 = 1.0
    }

    constructor() {
        (address aWeth,,) = DATA.getReserveTokensAddresses(WETH);
        (,, address variableDebtUsdc) = DATA.getReserveTokensAddresses(USDC);
        A_WETH = IERC20(aWeth);
        VARIABLE_DEBT_USDC = IERC20(variableDebtUsdc);
    }

    /// @dev [수정] WETH.withdraw 로 ETH 를 돌려받으려면 receive 가 있어야 한다.
    ///      엉뚱한 ETH 입금은 막기 위해 WETH 계약이 보낸 것만 받는다.
    receive() external payable {
        if (msg.sender != WETH) revert NotWeth();
    }

    /*//////////////////////////////////////////////////////////////
                    1. 플래시론으로 한 번에 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 를 자기자금으로, 담보가 그 3배인 포지션을 한 번에 연다.
    /// @dev ① USDC 플래시론 → (콜백) ② WETH 로 스왑 ③ 전부 담보로 ④ 원금+수수료만큼 USDC 대출 → Pool 이 회수
    // [개선] 소유자 확인을 직접 쓰지 않고 DeFiBase 의 onlyOwner 수정자를 쓴다.
    function openLeverageWithFlash(uint256 minHealthFactor) external payable onlyOwner {
        if (msg.value == 0) revert ZeroAmount();

        IWETH(WETH).deposit{value: msg.value}();
        _flash(USDC, flashAmountFor(msg.value), FlashAction.OPEN, minHealthFactor);

        emit PositionOpened(msg.value, collateralWeth(), debtUsdc());
    }

    /// @notice 보낸 amount(WETH) 로 담보를 3배로 만들 때 플래시론으로 빌릴 USDC (6자리).
    /// @dev [개선] 담보 = amount + 스왑으로 받은 WETH 이므로 스왑에서 (N-1)·amount 를 받아야 한다.
    ///      스왑이 수수료(0.05%)를 떼므로 그만큼 더 빌린다:  F = (N-1)·amount·가격 / (1 - 수수료)
    ///      기존의 "× 10001 / 10000" 은 0.01% 만 보정해 담보가 6 WETH 에 조금 못 미쳤고,
    ///      가격도 조작 가능한 slot0 를 썼다. 이제는 오라클 가격과 실제 수수료율로 계산한다.
    function flashAmountFor(uint256 amount) public view returns (uint256) {
        uint256 wethNeeded = amount * (TARGET_MULTIPLE - 1);
        return _oracleQuote(WETH, USDC, wethNeeded) * UNI_FEE_DENOMINATOR / (UNI_FEE_DENOMINATOR - UNI_FEE);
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
        // [개선] 열기·닫기 모두 USDC 플래시론만 쓴다. 다른 자산이면 흐름이 맞지 않으므로 거부한다.
        if (asset != USDC) revert WrongAsset();

        FlashCallbackData memory decoded = abi.decode(data, (FlashCallbackData));
        uint256 repayAmount = amount + premium;

        // [개선] 열기·닫기 처리를 별도 함수로 나눠 콜백을 짧게 유지한다.
        if (decoded.action == FlashAction.OPEN) {
            _onOpen(amount, repayAmount);
        } else {
            _onClose(amount, repayAmount);
        }

        // Pool 이 상환액을 가져가도록 승인한다.
        _safeApprove(USDC, address(POOL), repayAmount);

        // 최종 HF 가 사용자가 정한 하한보다 낮으면 전부 되돌린다. (닫기 후에는 부채가 0 이라 HF = 최대값)
        if (accountData().healthFactor < decoded.primary) revert NotHealthy();

        return true;
    }

    /// @dev 빌린 USDC 를 WETH 로 바꿔 자기자금과 함께 전부 담보로 넣고, 플래시론 상환액만큼 USDC 를 빌린다.
    function _onOpen(uint256 amount, uint256 repayAmount) internal {
        _swapExactIn(USDC, WETH, amount);
        _supply(WETH, IERC20(WETH).balanceOf(address(this)));
        POOL.borrow(USDC, repayAmount, VARIABLE_RATE, 0, address(this));
    }

    /// @dev 빌린 USDC 로 부채를 전액 갚고, 담보 WETH 를 모두 꺼낸 뒤, 플래시론 상환액만큼만 WETH 를 판다.
    function _onClose(uint256 amount, uint256 repayAmount) internal {
        _safeApprove(USDC, address(POOL), amount);
        POOL.repay(USDC, type(uint256).max, VARIABLE_RATE, address(this));
        POOL.withdraw(WETH, type(uint256).max, address(this));

        // [개선] 기존에는 exactInput 으로 1% 더 팔고 남은 USDC 를 다시 WETH 로 되돌렸다(스왑 2번, 수수료 2번).
        //        exactOutput 으로 상환에 필요한 USDC 를 정확히 받으면 스왑 1번으로 끝나고 USDC 가 남지 않는다.
        _swapExactOut(WETH, USDC, repayAmount);
    }

    /*//////////////////////////////////////////////////////////////
                    2. 루프로 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice "USDC 빌리기 → WETH 로 바꾸기 → 다시 담보로 넣기" 를 반복해 담보를 보낸 ETH 의 3배로 만든다.
    /// @dev 한 바퀴마다 남은 대출 한도의 95% 를 빌린다. 목표를 넘으면 모자란 만큼만 빌린다.
    ///      한도는 WETH 의 LTV 와 ETH 가격으로 정해지고, 스왑 수수료만큼 매 바퀴 조금씩 덜 들어간다.
    ///      maxLoops 안에 3배에 닿지 못하면 LeverageNotReached 로 전부 되돌린다.
    /// @return totalBorrowedUsdc 이번에 빌린 USDC 합계 (6자리)
    /// @return collateral        최종 담보 WETH (aToken 잔고)
    // [수정] 반환값을 선언만 하고 돌려주지 않던 것을, 실제 값을 돌려주도록 고쳤다.
    function openLeverageWithLoop(uint256 minHealthFactor, uint256 maxLoops)
        external
        payable
        onlyOwner
        returns (uint256 totalBorrowedUsdc, uint256 collateral)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (maxLoops == 0) revert ZeroLoops();

        IWETH(WETH).deposit{value: msg.value}();
        _supply(WETH, msg.value);

        uint256 targetAmount = msg.value * TARGET_MULTIPLE;

        for (uint256 i = 0; i < maxLoops; ++i) {
            uint256 current = collateralWeth();
            if (current >= targetAmount) break;

            uint256 borrowAmount = _usdcFromBase(accountData().availableBorrowsBase) * LOOP_BORROW_BPS / BPS;

            // [개선] 목표까지 남은 WETH 를 오라클로 USDC 환산하고(스왑 수수료 + 0.1% 여유 포함),
            //        한도가 그보다 크면 필요한 만큼만 빌린다. 기존에는 slot0 가격으로 비율을 계산했다.
            uint256 neededUsdc = _oracleQuote(WETH, USDC, targetAmount - current) * UNI_FEE_DENOMINATOR
                / (UNI_FEE_DENOMINATOR - UNI_FEE) * 1001 / 1000;
            if (borrowAmount > neededUsdc) borrowAmount = neededUsdc;

            // [수정] 빌릴 수 있는 양이 0 이면 Aave 가 borrow(0) 을 거부한다. 루프를 끝내고 아래에서 판정한다.
            if (borrowAmount == 0) break;

            POOL.borrow(USDC, borrowAmount, VARIABLE_RATE, 0, address(this));
            totalBorrowedUsdc += borrowAmount;
            _supply(WETH, _swapExactIn(USDC, WETH, borrowAmount));
        }

        collateral = collateralWeth();
        if (collateral < targetAmount) revert LeverageNotReached();
        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();

        emit PositionOpened(msg.value, collateral, debtUsdc());
    }

    /*//////////////////////////////////////////////////////////////
                              포지션 닫기
    //////////////////////////////////////////////////////////////*/

    /// @notice USDC 부채를 모두 갚고 담보 WETH 를 모두 꺼내, 남은 금액을 ETH 로 소유자에게 보낸다.
    /// @dev 흐름
    ///        ① 부채만큼 USDC 를 플래시론으로 빌린다
    ///        ② (콜백) 그 USDC 로 Aave 부채를 전액 상환한다            → 부채 0
    ///        ③ (콜백) 담보 WETH 를 전부 인출한다                     → 담보 0
    ///        ④ (콜백) 플래시론 원금 + 수수료만큼의 USDC 를 받도록 WETH 를 판다
    ///        ⑤ 남은 WETH 전부를 ETH 로 바꿔 소유자에게 보낸다
    // [수정] 소유자 확인을 되살렸다. 누구나 닫을 수 있으면 원하는 시점에 닫고 스왑을 샌드위치할 수 있다.
    function closePosition() external onlyOwner returns (uint256 ethReturned) {
        uint256 collateral = collateralWeth();
        uint256 debt = debtUsdc();

        if (debt > 0) {
            // [수정] 부채와 같은 USDC 를 빌린다. (기존: 항상 WETH 를 빌려 콜백의 USDC 상환이 실패)
            _flash(USDC, debt, FlashAction.CLOSE, 0);
        } else if (collateral > 0) {
            // [수정] 부채 없이 담보만 남은 경우. (기존: 부채를 다시 확인해 항상 거짓이던 조건)
            POOL.withdraw(WETH, type(uint256).max, address(this));
        }

        // [개선] ETH 로 바꿔 보내는 부분은 루프 닫기와 같으므로 _sendWethToOwnerAsEth 로 뺐다.
        ethReturned = _sendWethToOwnerAsEth();

        emit PositionClosed(debt, collateral, ethReturned);
    }

    /// @notice 플래시론 없이 "담보 일부 인출 → USDC 로 스왑 → 부채 상환" 을 반복해 포지션을 닫는다.
    /// @param maxLoops 상환을 반복할 최대 횟수. 이 안에 부채를 다 갚지 못하면 DebtNotRepaid 로 전부 되돌린다.
    /// @return ethReturned 소유자에게 보낸 ETH
    /// @return loops       실제로 상환한 횟수
    /// @dev 루프로 열기의 역순이다. 한 바퀴의 흐름:
    ///        ① 청산기준을 지키며 꺼낼 수 있는 담보의 95% 를 계산한다 (_withdrawableWeth)
    ///        ② 그 안에서 남은 부채를 한 번에 갚을 수 있으면 → 필요한 만큼만 꺼내 exactOutput 으로 부채 USDC 를 정확히 받는다
    ///           모자라면                                   → 꺼낼 수 있는 만큼 꺼내 전부 USDC 로 바꾼다
    ///        ③ 받은 USDC 로 부채를 갚는다 → HF 가 올라가 다음 바퀴에 더 많이 꺼낼 수 있다
    ///      부채가 0 이 되면 남은 담보를 모두 꺼내 ETH 로 소유자에게 보낸다.
    ///
    ///      플래시론 닫기와 비교
    ///        + 플래시론 수수료(0.05%)가 없다
    ///        - 여러 바퀴를 돌아 가스가 더 든다
    ///        - HF 가 1 에 가까우면 한 바퀴에 꺼낼 수 있는 양이 작아 바퀴 수가 크게 늘고,
    ///          HF ≤ 1 이면 아예 꺼낼 수 없어 닫지 못한다. (플래시론은 "먼저 갚고 나중에 꺼내므로" 가능)
    function closePositionLoop(uint256 maxLoops)
        external
        onlyOwner
        returns (uint256 ethReturned, uint256 loops)
    {
        if (maxLoops == 0) revert ZeroLoops();

        uint256 collateral = collateralWeth();
        uint256 debt = debtUsdc();

        for (; loops < maxLoops; ++loops) {
            uint256 remaining = debtUsdc();
            if (remaining == 0) break;

            // ① 이번 바퀴에 꺼낼 수 있는 WETH
            uint256 withdrawable = _withdrawableWeth();
            if (withdrawable == 0) revert NoWithdrawableCollateral();

            // ② 남은 부채를 한 번에 갚는 데 필요한 WETH (exactOutput 의 최대 지불액과 같은 식)
            uint256 wethForAll = _oracleQuote(USDC, WETH, remaining) * (BPS + MAX_SLIPPAGE_BPS) / BPS;

            if (withdrawable >= wethForAll) {
                // 마지막 바퀴: 필요한 만큼만 꺼내 부채 USDC 를 정확히 받는다. 남는 WETH 는 아래에서 함께 돌려준다.
                POOL.withdraw(WETH, wethForAll, address(this));
                _swapExactOut(WETH, USDC, remaining);
            } else {
                POOL.withdraw(WETH, withdrawable, address(this));
                _swapExactIn(WETH, USDC, withdrawable);
            }

            // ③ 상환. 남은 부채를 모두 갚을 만큼 있으면 type(uint256).max 로 갚아
            //    부채토큰의 반올림 때문에 1 wei 가 남는 일을 막는다.
            uint256 usdcBal = IERC20(USDC).balanceOf(address(this));
            _safeApprove(USDC, address(POOL), usdcBal);
            POOL.repay(USDC, usdcBal >= remaining ? type(uint256).max : usdcBal, VARIABLE_RATE, address(this));
        }

        if (debtUsdc() > 0) revert DebtNotRepaid();

        // 부채가 0 이니 남은 담보를 모두 꺼낸다.
        if (collateralWeth() > 0) POOL.withdraw(WETH, type(uint256).max, address(this));

        ethReturned = _sendWethToOwnerAsEth();

        emit PositionClosed(debt, collateral, ethReturned);
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    /// @notice 현재 포지션.
    /// @return aWethBal       담보로 들어간 WETH (aToken 잔고, 이자 포함)
    /// @return debtUsdcBal    빌린 USDC (변동금리 부채토큰 잔고, 이자 포함, 6자리)
    /// @return collateralBase 담보 가치 (USD, 8자리)
    /// @return debtBase       부채 가치 (USD, 8자리)
    /// @return healthFactor   건강도 (1e18 = 1.0)
    function position()
        external
        view
        returns (uint256 aWethBal, uint256 debtUsdcBal, uint256 collateralBase, uint256 debtBase, uint256 healthFactor)
    {
        aWethBal = collateralWeth();
        debtUsdcBal = debtUsdc();
        (collateralBase, debtBase,,,, healthFactor) = POOL.getUserAccountData(address(this));
    }

    /// @notice [개선] 담보로 들어간 WETH (aToken 잔고, 이자 포함).
    function collateralWeth() public view returns (uint256) {
        return A_WETH.balanceOf(address(this));
    }

    /// @notice [개선] 빌린 USDC (변동금리 부채토큰 잔고, 이자 포함, 6자리).
    function debtUsdc() public view returns (uint256) {
        return VARIABLE_DEBT_USDC.balanceOf(address(this));
    }

    function accountData() public view returns (AccountData memory d) {
        (d.totalCollateralBase, d.totalDebtBase, d.availableBorrowsBase, d.liquidationThreshold, d.ltv, d.healthFactor)
        = POOL.getUserAccountData(address(this));
    }

    /// @notice Uniswap 풀의 현재 가격. WETH 1개당 USDC (소수 6자리).
    /// @dev [개선] 조회용으로만 남긴다. slot0 는 같은 블록 안에서 조작할 수 있으므로 금액 계산에는 쓰지 않는다.
    function spotUsdcPerWeth() public view returns (uint256) {
        (uint160 sqrtPriceX96,,,,,,) = UNI_V3_POOL.slot0();
        return _sqrtPriceToUsdcPerWeth(sqrtPriceX96);
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    /// @dev [수정] 빌릴 자산을 인자로 받는다. (기존: WETH 고정)
    function _flash(address asset, uint256 amount, FlashAction action, uint256 minHealthFactor) internal {
        bytes memory data =
            abi.encode(FlashCallbackData({action: action, primary: minHealthFactor, target: address(0)}));
        POOL.flashLoanSimple(address(this), asset, amount, data, 0);
    }

    function _supply(address asset, uint256 amount) internal {
        _safeApprove(asset, address(POOL), amount);
        POOL.supply(asset, amount, address(this), 0);
    }

    /// @dev 계약의 WETH 전부를 ETH 로 바꿔 소유자에게 보낸다. 보낼 것이 없으면 아무것도 하지 않는다.
    function _sendWethToOwnerAsEth() internal returns (uint256 amount) {
        amount = IERC20(WETH).balanceOf(address(this));
        if (amount == 0) return 0;

        IWETH(WETH).withdraw(amount); // receive() 로 ETH 를 받는다
        (bool ok,) = owner.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }

    /// @dev HF ≥ 1 을 지키며 지금 꺼낼 수 있는 WETH 의 95%.
    ///      HF = 담보 × 청산기준 / 부채 ≥ 1  이려면  담보 ≥ 부채 / 청산기준.
    ///      그 이상인 부분만 꺼낼 수 있다:  여유 = 담보 - 부채 / 청산기준   (USD 8자리)
    function _withdrawableWeth() internal view returns (uint256) {
        AccountData memory d = accountData();
        if (d.liquidationThreshold == 0) return 0;

        // 나눗셈을 올림해 최소 담보를 크게 잡는다. (작게 잡으면 Aave 의 HF 검사에 걸릴 수 있다)
        uint256 minCollateralBase = (d.totalDebtBase * BPS + d.liquidationThreshold - 1) / d.liquidationThreshold;
        if (d.totalCollateralBase <= minCollateralBase) return 0;

        uint256 freeBase = (d.totalCollateralBase - minCollateralBase) * LOOP_WITHDRAW_BPS / BPS;
        return freeBase * 1e18 / ORACLE.getAssetPrice(WETH);
    }

    /// @dev USD(8자리) 금액을 USDC(6자리) 수량으로 바꾼다. 오라클의 USDC 가격(≈ 1e8)으로 나눈다.
    ///      [개선] 쓰지 않는 _wethFromBase 는 제거.
    function _usdcFromBase(uint256 amountBase) internal view returns (uint256) {
        return amountBase * 1e6 / ORACLE.getAssetPrice(USDC);
    }

    /// @dev [수정] 오라클 가격으로 tokenIn amountIn 개가 tokenOut 몇 개인지 환산한다.
    ///      out = in × 가격(in) × 10^소수(out) / (가격(out) × 10^소수(in))
    function _oracleQuote(address tokenIn, address tokenOut, uint256 amountIn) internal view returns (uint256) {
        uint256 numerator = amountIn * ORACLE.getAssetPrice(tokenIn) * 10 ** IERC20(tokenOut).decimals();
        uint256 denominator = ORACLE.getAssetPrice(tokenOut) * 10 ** IERC20(tokenIn).decimals();
        return numerator / denominator;
    }

    /// @dev 정해진 양을 내고 최소 (오라클 환산액 × 99%) 이상을 받는다.
    /// @dev deadline = block.timestamp 는 "이 트랜잭션 안에서" 라는 뜻이라 사실상 제한이 없다.
    ///      이 계약은 소유자의 트랜잭션 안에서만 스왑하므로, 오래 대기한 트랜잭션은 minOut 과 minHealthFactor 로 막는다.
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256) {
        // [수정] 기존의 amountOutMinimum = 0 은 샌드위치 공격에 그대로 노출된다. 오라클 환산으로 minOut 을 잡는다.
        uint256 minOut = _oracleQuote(tokenIn, tokenOut, amountIn) * (BPS - MAX_SLIPPAGE_BPS) / BPS;
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, minOut);
    }

    /// @dev [개선] 정해진 양(amountOut)을 정확히 받고, 내는 양은 최대 (오라클 환산액 × 101%) 로 제한한다.
    function _swapExactOut(address tokenIn, address tokenOut, uint256 amountOut) internal returns (uint256 amountIn) {
        uint256 maxIn = _oracleQuote(tokenOut, tokenIn, amountOut) * (BPS + MAX_SLIPPAGE_BPS) / BPS;
        amountIn = _swapV3ExactOut(tokenIn, tokenOut, UNI_FEE, amountOut, maxIn);
    }

    /// @dev raw 가격 P = (sqrtPriceX96 / 2^96)^2 = WETH-wei / USDC-wei.
    ///      WETH 1개(1e18 wei)의 USDC-wei 값 = 1e18 / P = 1e18 · 2^192 / sqrtPriceX96^2
    ///      sqrtPriceX96^2 는 최대 2^320 이 될 수 있지만 이 풀의 값(약 2^110)이면 2^256 안에 들어간다.
    function _sqrtPriceToUsdcPerWeth(uint160 sqrtPriceX96) internal pure returns (uint256) {
        uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
        return FullMath.mulDiv(1e18, 1 << 192, priceX192);
    }
}
