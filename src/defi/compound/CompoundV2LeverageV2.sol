// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Tokens} from "../common/DeFiBase.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {FlashAction} from "../common/FlashCallback.sol";
import {
    ICToken,
    ICErc20,
    ICEther,
    IComptroller,
    ICompoundOracle,
    IWETH
} from "../interfaces/ICompoundV2.sol";
import {IUniswapV2Pair, IUniswapV2Callee} from "../interfaces/IUniswapV2.sol";

/// @title CompoundV2LeverageV2
/// @notice ETH 를 담보(cETH)로 넣고 USDC 를 빌려(cUSDC) ETH 를 더 사는 "ETH 3배 롱" 포지션.
///         AaveV3LeverageV2 (src/real/AaveV3LeverageV2.sol) 의 Compound V2 판이다.
///
///         열기: openLeverageWithFlash / openLeverageWithLoop
///         닫기: closePosition (플래시)   / closePositionLoop (플래시 없이 반복)
///
/// @dev CompoundV2Leverage(담보·부채 모두 ETH)와 달리 부채가 USDC 라 ETH 가격이 내려가면 HF 가 떨어진다.
///
///      플래시 경로 — "플래시 스왑 자체가 스왑이다"
///        Compound 에는 플래시론이 없다. Aave 판은 "USDC 플래시론 → V3 에서 WETH 로 스왑" 두 단계지만,
///        여기서는 Uniswap V2 플래시 스왑을 **다른 토큰으로 갚는** 방식으로 한 번에 처리한다.
///          열기: 페어에서 WETH 를 먼저 받고 → 담보로 넣고 → cUSDC 에서 빌린 USDC 로 갚는다
///          닫기: 페어에서 USDC 를 먼저 받고 → 부채를 갚고 → 꺼낸 담보 ETH 로 갚는다
///        갚을 양 = getAmountIn(받은 양)  (V2 수수료 0.3% + 가격 영향 포함)
///        비용: Aave 판(플래시 0.05% + 스왑 0.05%)보다 비싸지만 스왑이 따로 없어 흐름이 단순하다.
///
///      루프 경로는 Aave 판과 같이 Uniswap V3 0.05% 풀에서 스왑한다.
///
///      가격 기준
///        - 금액 계산과 스왑 보호(최소 수령액·최대 지불액)는 모두 Compound 오라클을 쓴다.
///        - V2 페어 준비금(=플래시 상환액)과 V3 slot0 는 같은 블록 안에서 조작할 수 있으므로,
///          오라클 환산액보다 MAX_SLIPPAGE_BPS 넘게 불리하면 되돌린다.
///
///      Compound 특유의 처리
///        - cETH 는 네이티브 ETH 만 받으므로 WETH 와 오갈 때 감싸고(deposit) 푼다(withdraw).
///        - enterMarkets 를 해야 예치금이 담보가 된다.
///        - 옛 cToken 은 실패해도 revert 하지 않으므로 반환 코드를 _check 로 확인한다.
///        - 담보계수(82.5%) 하나가 대출 한도이자 청산 기준이다. (Aave 는 LTV 81% < 청산기준 84%)
contract CompoundV2LeverageV2 is UniswapSwaps, IUniswapV2Callee {
    address internal constant WETH = Tokens.WETH;
    address internal constant USDC = Tokens.USDC;

    IComptroller public constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    ICEther public constant CETH = ICEther(0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5);
    ICErc20 public constant CUSDC = ICErc20(0x39AA39c021dfbaE8faC545936693aC917d5E7563);

    /// @dev 플래시 스왑용 USDC/WETH V2 페어. token0 = USDC, token1 = WETH.
    IUniswapV2Pair public constant UNI_V2_PAIR =
        IUniswapV2Pair(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc);

    /// @dev 루프용 스왑. USDC/WETH 0.05% 풀.
    // 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500; // 0.05%  (Uniswap V3 수수료 단위: 1e6 = 100%)

    uint256 public constant MANTISSA = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 internal constant UNI_FEE_DENOMINATOR = 1_000_000;

    uint256 public constant TARGET_MULTIPLE = 3;
    uint256 public constant LOOP_BORROW_BPS = 9_500;
    /// @dev 루프로 닫을 때 한 바퀴에 꺼내는 양 = "한도를 지키며 꺼낼 수 있는 담보" 의 95%.
    uint256 public constant LOOP_WITHDRAW_BPS = 9_500;
    /// @dev 오라클 환산액보다 1% 넘게 불리한 스왑·플래시 상환은 되돌린다.
    uint256 public constant MAX_SLIPPAGE_BPS = 100;

    // 열기/닫기 구분은 공유 FlashAction(OPEN/CLOSE)을 쓴다. 콜백 데이터는 (FlashAction, ownFunds) 튜플.
    bool private _flashActive;

    error ZeroAmount();
    error ZeroLoops();
    error NotPair();
    error FlashNotActive();
    error NotHealthy();
    error LeverageNotReached();
    error NotEthSource();
    error EthTransferFailed();
    error NotEnoughCollateral();
    error DebtNotRepaid(); //            maxLoops 안에 부채를 다 갚지 못함
    error NoWithdrawableCollateral(); // liquidity = 0 이라 담보를 한 푼도 꺼낼 수 없음
    error SlippageTooHigh(uint256 paid, uint256 maxAllowed);
    error CompoundError(uint256 code);

    /// @param amount 열 때 보낸 ETH
    event PositionOpened(uint256 amount, uint256 collateralEth, uint256 debtUsdc);
    event PositionClosed(uint256 debtRepaid, uint256 collateralWithdrawn, uint256 ethReturned);

    /// @notice 계정 요약. 가치는 모두 USD, 소수 18자리.
    struct AccountData {
        uint256 collateralValue; // 담보 가치 (담보계수 적용 전)
        uint256 borrowLimit; //     담보 가치 × 담보계수  ← 대출 한도이자 청산 기준
        uint256 debtValue; //       부채 가치
        uint256 liquidity; //       더 빌릴 수 있는 가치
        uint256 shortfall; //       부족분. 0 보다 크면 청산 대상
        uint256 healthFactor; //    borrowLimit / debtValue (1e18 = 1.0)
    }

    /// @dev ETH 는 WETH.withdraw 와 cETH(redeem) 에서만 받는다. 둘 다 transfer(2300 gas)로 보내므로
    ///      저장소를 건드리지 않는 비교만 한다.
    receive() external payable {
        if (msg.sender != WETH && msg.sender != address(CETH)) revert NotEthSource();
    }

    /*//////////////////////////////////////////////////////////////
                    1. 플래시 스왑으로 한 번에 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 를 자기자금으로, 담보가 그 3배인 포지션을 한 번에 연다.
    /// @dev ① 페어에서 WETH 2배를 받는다 → (콜백) ② ETH 로 풀어 자기자금과 함께 전부 담보로
    ///      ③ getAmountIn 만큼 USDC 를 cUSDC 에서 빌린다 ④ 그 USDC 로 페어에 갚는다
    function openLeverageWithFlash(uint256 minHealthFactor) external payable onlyOwner {
        if (msg.value == 0) revert ZeroAmount();

        _flash(0, msg.value * (TARGET_MULTIPLE - 1), abi.encode(FlashAction.OPEN, msg.value));

        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
        emit PositionOpened(msg.value, collateralEth(), debtUsdc());
    }

    /// @notice 지금 플래시로 열면 지게 될 USDC 부채 (6자리) = 페어에 갚을 USDC.
    function quoteFlashOpenDebt(uint256 amount) external view returns (uint256) {
        (uint112 reserveUsdc, uint112 reserveWeth,) = UNI_V2_PAIR.getReserves();
        return _getAmountIn(amount * (TARGET_MULTIPLE - 1), reserveUsdc, reserveWeth);
    }

    /// @dev 페어가 토큰을 보낸 직후 호출한다. 콜백이 끝나면 페어가 k 를 검사한다.
    ///      콜백 안의 getReserves 는 아직 스왑 전 준비금이다 (_update 는 검사 뒤에 실행).
    function uniswapV2Call(address sender, uint256 amount0, uint256 amount1, bytes calldata data)
        external
        override
    {
        if (msg.sender != address(UNI_V2_PAIR)) revert NotPair();
        if (sender != address(this) || !_flashActive) revert FlashNotActive();

        (FlashAction action, uint256 ownFunds) = abi.decode(data, (FlashAction, uint256));
        (uint112 reserveUsdc, uint112 reserveWeth,) = UNI_V2_PAIR.getReserves();

        if (action == FlashAction.OPEN) {
            _onOpen(amount1, ownFunds, reserveUsdc, reserveWeth);
        } else {
            _onClose(amount0, reserveUsdc, reserveWeth);
        }
    }

    /// @dev 받은 WETH 를 ETH 로 풀어 자기자금과 함께 담보로 넣고, 갚을 USDC 를 빌려 페어에 보낸다.
    function _onOpen(uint256 wethIn, uint256 ownFunds, uint256 reserveUsdc, uint256 reserveWeth)
        internal
    {
        IWETH(WETH).withdraw(wethIn);
        _enterMarket();
        CETH.mint{value: ownFunds + wethIn}(); // 실패하면 문자열로 revert

        uint256 usdcOwed = _getAmountIn(wethIn, reserveUsdc, reserveWeth);
        _checkMaxIn(usdcOwed, _oracleQuote(WETH, USDC, wethIn));

        _check(CUSDC.borrow(usdcOwed));
        _safeTransfer(USDC, address(UNI_V2_PAIR), usdcOwed);
    }

    /// @dev 받은 USDC 로 부채를 전액 갚고, 담보를 모두 꺼내, 갚을 만큼만 WETH 로 감싸 페어에 보낸다.
    function _onClose(uint256 usdcIn, uint256 reserveUsdc, uint256 reserveWeth) internal {
        _safeApprove(USDC, address(CUSDC), usdcIn);
        _check(CUSDC.repayBorrow(type(uint256).max)); // 이자 포함 전액
        _check(CETH.redeem(CETH.balanceOf(address(this))));

        uint256 wethOwed = _getAmountIn(usdcIn, reserveWeth, reserveUsdc);
        _checkMaxIn(wethOwed, _oracleQuote(USDC, WETH, usdcIn));
        if (address(this).balance < wethOwed) revert NotEnoughCollateral();

        IWETH(WETH).deposit{value: wethOwed}();
        _safeTransfer(WETH, address(UNI_V2_PAIR), wethOwed);
    }

    /*//////////////////////////////////////////////////////////////
                        2. 루프로 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice "USDC 빌리기 → WETH 로 바꾸기 → ETH 로 풀어 다시 담보로" 를 반복해 담보를 3배로 만든다.
    /// @dev 한 바퀴마다 남은 대출 한도의 95% 를 빌린다. 목표까지 필요한 것보다 많으면 필요한 만큼만 빌린다.
    ///      maxLoops 안에 3배에 닿지 못하면 LeverageNotReached 로 전부 되돌린다.
    /// @return totalBorrowedUsdc 이번에 빌린 USDC 합계 (6자리)
    /// @return collateral        최종 담보 ETH
    function openLeverageWithLoop(uint256 minHealthFactor, uint256 maxLoops)
        external
        payable
        onlyOwner
        returns (uint256 totalBorrowedUsdc, uint256 collateral)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (maxLoops == 0) revert ZeroLoops();

        _enterMarket();
        CETH.mint{value: msg.value}();

        uint256 targetAmount = msg.value * TARGET_MULTIPLE;

        for (uint256 i = 0; i < maxLoops; ++i) {
            uint256 current = collateralEth();
            if (current >= targetAmount) break;

            uint256 borrowAmount = availableBorrowUsdc() * LOOP_BORROW_BPS / BPS;

            // 목표까지 남은 ETH 를 오라클로 USDC 환산 (스왑 수수료 + 0.1% 여유 포함)
            uint256 neededUsdc = _oracleQuote(WETH, USDC, targetAmount - current)
                * UNI_FEE_DENOMINATOR * 1001 / ((UNI_FEE_DENOMINATOR - UNI_FEE) * 1000);
            if (borrowAmount > neededUsdc) borrowAmount = neededUsdc;
            if (borrowAmount == 0) break;

            _check(CUSDC.borrow(borrowAmount));
            totalBorrowedUsdc += borrowAmount;

            uint256 wethOut = _swapExactIn(USDC, WETH, borrowAmount);
            IWETH(WETH).withdraw(wethOut);
            CETH.mint{value: wethOut}();
        }

        collateral = collateralEth();
        if (collateral < targetAmount) revert LeverageNotReached();
        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();

        emit PositionOpened(msg.value, collateral, debtUsdc());
    }

    /*//////////////////////////////////////////////////////////////
                              포지션 닫기
    //////////////////////////////////////////////////////////////*/

    /// @notice USDC 부채를 모두 갚고 담보를 모두 꺼내, 남은 ETH 를 소유자에게 보낸다.
    /// @dev ① 페어에서 부채만큼 USDC 를 받는다 → (콜백) ② 부채 전액 상환 ③ cETH 전부 인출
    ///      ④ getAmountIn 만큼 WETH 로 페어에 갚는다 → ⑤ 남은 ETH 를 소유자에게
    function closePosition() external onlyOwner returns (uint256 ethReturned) {
        // 이자를 반영한 최신 값. (상태를 바꾸므로 view 가 아니다)
        uint256 debt = CUSDC.borrowBalanceCurrent(address(this));
        uint256 collateral = CETH.balanceOfUnderlying(address(this));

        if (debt > 0) {
            _flash(debt, 0, abi.encode(FlashAction.CLOSE, uint256(0)));
        } else if (CETH.balanceOf(address(this)) > 0) {
            _check(CETH.redeem(CETH.balanceOf(address(this))));
        }

        ethReturned = _sendAllToOwner();
        emit PositionClosed(debt, collateral, ethReturned);
    }

    /// @notice 플래시 없이 "담보 일부 인출 → USDC 로 스왑 → 부채 상환" 을 반복해 포지션을 닫는다.
    /// @param maxLoops 상환을 반복할 최대 횟수. 이 안에 부채를 다 갚지 못하면 DebtNotRepaid 로 전부 되돌린다.
    /// @return ethReturned 소유자에게 보낸 ETH
    /// @return loops       실제로 상환한 횟수
    /// @dev 한 바퀴:
    ///        ① 한도를 지키며 꺼낼 수 있는 담보의 95% 를 계산한다 (_withdrawableEth)
    ///        ② 남은 부채를 한 번에 갚을 수 있으면 → 필요한 만큼만 꺼내 exactOutput 으로 부채 USDC 를 정확히 받는다
    ///           모자라면                         → 꺼낼 수 있는 만큼 꺼내 전부 USDC 로 바꾼다
    ///        ③ 받은 USDC 로 부채를 갚는다 → 한도가 늘어 다음 바퀴에 더 많이 꺼낼 수 있다
    ///      shortfall 상태(HF < 1)에서는 한 푼도 꺼낼 수 없어 닫지 못한다. 플래시 닫기는 가능하다.
    function closePositionLoop(uint256 maxLoops)
        external
        onlyOwner
        returns (uint256 ethReturned, uint256 loops)
    {
        if (maxLoops == 0) revert ZeroLoops();

        uint256 debt = CUSDC.borrowBalanceCurrent(address(this)); // 이자를 먼저 반영한다
        uint256 collateral = CETH.balanceOfUnderlying(address(this));

        for (; loops < maxLoops; ++loops) {
            uint256 remaining = debtUsdc();
            if (remaining == 0) break;

            // ① 이번 바퀴에 꺼낼 수 있는 ETH
            uint256 withdrawable = _withdrawableEth();
            if (withdrawable == 0) revert NoWithdrawableCollateral();

            // ② 남은 부채를 한 번에 갚는 데 필요한 WETH (exactOutput 의 최대 지불액과 같은 식)
            uint256 wethForAll =
                _oracleQuote(USDC, WETH, remaining) * (BPS + MAX_SLIPPAGE_BPS) / BPS;

            if (withdrawable >= wethForAll) {
                _redeemAsWeth(wethForAll);
                _swapExactOut(WETH, USDC, remaining);
            } else {
                _redeemAsWeth(withdrawable);
                _swapExactIn(WETH, USDC, withdrawable);
            }

            // ③ 상환. 전액을 갚을 수 있으면 type(uint256).max 로 이자 1 wei 까지 정확히 갚는다.
            uint256 usdcBal = _balanceOf(USDC);
            _safeApprove(USDC, address(CUSDC), usdcBal);
            _check(CUSDC.repayBorrow(usdcBal >= remaining ? type(uint256).max : usdcBal));
        }

        if (debtUsdc() > 0) revert DebtNotRepaid();

        uint256 cBal = CETH.balanceOf(address(this));
        if (cBal > 0) _check(CETH.redeem(cBal));

        ethReturned = _sendAllToOwner();
        emit PositionClosed(debt, collateral, ethReturned);
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    /// @notice 현재 포지션. 마지막 accrueInterest 시점 기준이다.
    /// @return suppliedEth     담보로 들어간 ETH (cETH 잔고 × 환율)
    /// @return debtUsdcBal     빌린 USDC (이자 포함, 6자리)
    /// @return collateralValue 담보 가치 (USD, 18자리)
    /// @return debtValue       부채 가치 (USD, 18자리)
    /// @return healthFactor    건강도 (1e18 = 1.0)
    function position()
        external
        view
        returns (
            uint256 suppliedEth,
            uint256 debtUsdcBal,
            uint256 collateralValue,
            uint256 debtValue,
            uint256 healthFactor
        )
    {
        suppliedEth = collateralEth();
        debtUsdcBal = debtUsdc();
        AccountData memory d = accountData();
        (collateralValue, debtValue, healthFactor) =
        (d.collateralValue, d.debtValue, d.healthFactor);
    }

    /// @notice 담보로 들어간 ETH = cETH 잔고 × 환율 / 1e18.
    function collateralEth() public view returns (uint256) {
        return CETH.balanceOf(address(this)) * CETH.exchangeRateStored() / MANTISSA;
    }

    /// @notice 빌린 USDC (이자 포함, 6자리).
    function debtUsdc() public view returns (uint256) {
        return CUSDC.borrowBalanceStored(address(this));
    }

    /// @notice 계정 요약. 한도는 Comptroller 의 liquidity 에서 역산한다 (borrowLimit = debt + liquidity - shortfall).
    function accountData() public view returns (AccountData memory d) {
        uint256 err;
        (err, d.liquidity, d.shortfall) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);

        d.collateralValue = collateralEth() * _price(WETH) / MANTISSA;
        d.debtValue = debtUsdc() * _price(USDC) / MANTISSA;
        d.borrowLimit = d.debtValue + d.liquidity - d.shortfall;
        d.healthFactor =
            d.debtValue == 0 ? type(uint256).max : d.borrowLimit * MANTISSA / d.debtValue;
    }

    /// @notice 지금 더 빌릴 수 있는 USDC (6자리).
    function availableBorrowUsdc() public view returns (uint256) {
        (uint256 err, uint256 liquidity,) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);
        return liquidity * MANTISSA / _price(USDC);
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _flash(uint256 usdcOut, uint256 wethOut, bytes memory data) internal {
        _flashActive = true;
        UNI_V2_PAIR.swap(usdcOut, wethOut, address(this), data);
        _flashActive = false;
    }

    function _check(uint256 err) internal pure {
        if (err != 0) revert CompoundError(err);
    }

    function _enterMarket() internal {
        address[] memory markets = new address[](1);
        markets[0] = address(CETH);
        _check(COMPTROLLER.enterMarkets(markets)[0]);
    }

    /// @dev 담보에서 ETH 를 꺼내 WETH 로 감싼다 (Uniswap 은 WETH 만 다룬다).
    function _redeemAsWeth(uint256 amount) internal {
        _check(CETH.redeemUnderlying(amount));
        IWETH(WETH).deposit{value: amount}();
    }

    /// @dev 계약의 WETH·ETH 전부를 ETH 로 소유자에게 보낸다. 남은 USDC 가 있으면 그대로 보낸다.
    function _sendAllToOwner() internal returns (uint256 amount) {
        uint256 wethBal = _balanceOf(WETH);
        if (wethBal > 0) IWETH(WETH).withdraw(wethBal);

        uint256 usdcBal = _balanceOf(USDC);
        if (usdcBal > 0) _safeTransfer(USDC, owner, usdcBal);

        amount = address(this).balance;
        if (amount == 0) return 0;
        (bool ok,) = owner.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }

    /// @dev 한도를 지키며 지금 꺼낼 수 있는 ETH 의 95%.
    ///      담보를 v 만큼 꺼내면 한도가 v × 담보계수 만큼 준다. 줄어도 되는 한도는 liquidity 이므로
    ///        꺼낼 수 있는 가치 = liquidity / 담보계수
    function _withdrawableEth() internal view returns (uint256) {
        (uint256 err, uint256 liquidity,) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);
        if (liquidity == 0) return 0;

        (, uint256 cf,) = COMPTROLLER.markets(address(CETH));
        uint256 freeValue = liquidity * MANTISSA * LOOP_WITHDRAW_BPS / (cf * BPS);
        return freeValue * MANTISSA / _price(WETH);
    }

    /// @dev Compound 오라클 가격. USD × 1e(36 - 소수자리) 라서 "수량 × 가격 / 1e18" 이 항상 USD(18자리)다.
    function _price(address token) internal view returns (uint256) {
        address cToken = token == WETH ? address(CETH) : address(CUSDC);
        return ICompoundOracle(COMPTROLLER.oracle()).getUnderlyingPrice(cToken);
    }

    /// @dev 오라클로 tokenIn amountIn 개가 tokenOut 몇 개인지 환산한다.
    ///      가격에 소수자리가 이미 반영돼 있어 out = in × 가격(in) / 가격(out) 이면 된다.
    function _oracleQuote(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        view
        returns (uint256)
    {
        return amountIn * _price(tokenIn) / _price(tokenOut);
    }

    /// @dev 실제로 내는 양이 오라클 환산액 × (1 + 1%) 를 넘으면 되돌린다.
    function _checkMaxIn(uint256 paid, uint256 oracleAmount) internal pure {
        uint256 maxAllowed = oracleAmount * (BPS + MAX_SLIPPAGE_BPS) / BPS;
        if (paid > maxAllowed) revert SlippageTooHigh(paid, maxAllowed);
    }

    /// @dev UniswapV2Library.getAmountIn: amountOut 을 받으려면 넣어야 하는 양 (수수료 0.3% 포함).
    function _getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        internal
        pure
        returns (uint256)
    {
        return reserveIn * amountOut * 1000 / ((reserveOut - amountOut) * 997) + 1;
    }

    /// @dev 정해진 양을 내고 최소 (오라클 환산액 × 99%) 이상을 받는다.
    /// @dev single-hop 스왑. 오라클 환산으로 minOut 을 잡고 공유 믹스인에 위임한다.
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256)
    {
        uint256 minOut = _oracleQuote(tokenIn, tokenOut, amountIn) * (BPS - MAX_SLIPPAGE_BPS) / BPS;
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, minOut);
    }

    /// @dev 정해진 양(amountOut)을 정확히 받고, 내는 양은 최대 (오라클 환산액 × 101%) 로 제한한다.
    function _swapExactOut(address tokenIn, address tokenOut, uint256 amountOut)
        internal
        returns (uint256 amountIn)
    {
        uint256 maxIn = _oracleQuote(tokenOut, tokenIn, amountOut) * (BPS + MAX_SLIPPAGE_BPS) / BPS;
        amountIn = _swapV3ExactOut(tokenIn, tokenOut, UNI_FEE, amountOut, maxIn);
    }
}
