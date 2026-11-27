// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Tokens} from "../common/DeFiBase.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {
    ICToken,
    ICErc20,
    ICEther,
    IComptroller,
    ICompoundOracle,
    IJumpRateModel,
    IWETH
} from "../interfaces/ICompoundV2.sol";
import {IUniswapV2Pair, IUniswapV2Callee} from "../interfaces/IUniswapV2.sol";

/// @title CompoundV2Actions
/// @notice 메인넷 Compound V2 와 상호작용하는 예제.
///
///         1. 예치 / 인출        — mint / redeem  (cToken 이 예치 증서, 환율이 오르며 이자가 쌓인다)
///         2. 담보 지정          — enterMarkets   (예치만으로는 담보가 아니다!)
///         3. 대출 / 상환        — borrow / repayBorrow
///         4. 계정 유동성        — liquidity / shortfall,  shortfall > 0 이면 청산 대상
///         5. 금리 모델          — 이용률 U 와 Jump Rate (kink 를 넘으면 금리가 급등), reserve factor
///         6. 레버리지           — 담보 → 대출 → 스왑 → 재담보 를 반복
///         7. 청산               — 부채 일부를 대신 갚고 담보 cToken 을 8% 할증해 받는다
///         8. 플래시 청산        — Uniswap V2 플래시 스왑으로 USDC 를 빌려 청산하고, 받은 ETH 로 갚는다.
///                                 자기 자본 없이 청산 보너스만 챙긴다.
///
/// @dev Aave 와 다른 점
///      - 예치금이 cToken 수량은 그대로, "환율(exchangeRate)" 이 오르는 방식으로 이자가 붙는다.
///        (Aave 의 aToken 은 수량 자체가 늘어난다.)
///      - 담보로 쓰려면 enterMarkets 를 따로 호출해야 한다.
///      - 담보계수(collateral factor) 하나가 대출 한도이자 청산 기준이다.
///        Aave 처럼 LTV < 청산기준 의 완충 구간이 없어서, 한도까지 빌리면 이자 한 블록에 바로 청산 대상이 된다.
///      - 이자는 블록 단위로 붙는다. 시간(vm.warp)만 흐르고 블록(vm.roll)이 그대로면 이자는 0 이다.
///      - 옛 cToken 은 실패해도 revert 하지 않고 에러 코드를 반환한다 → _check() 로 반드시 확인한다.
///      - 플래시론 기능이 없다. 그래서 8 번은 Uniswap V2 플래시 스왑을 빌려 쓴다.
///
///      단위 정리
///      - 계정 가치(liquidity, shortfall, Account): USD, 소수 18자리
///      - 오라클 가격: USD × 1e(36 - 기초자산 소수자리).  수량 × 가격 / 1e18 = USD(18자리)
///      - collateralFactor, closeFactor, liquidationIncentive, reserveFactor, 이용률: 1e18 = 100%
///      - 금리: 블록당, 1e18 = 100%
///
///      메인넷 Compound V2 는 폐지 단계라 mint/borrow 가 멈춰 있다. 테스트는 거버넌스(Timelock)
///      권한으로 일시정지를 풀어 폐지 이전의 동작을 재현한다 (Aave V2 예제와 같은 방식).
contract CompoundV2Actions is UniswapSwaps, IUniswapV2Callee {
    IComptroller public constant COMPTROLLER = IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    ICEther public constant CETH = ICEther(0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5);
    ICErc20 public constant CUSDC = ICErc20(0x39AA39c021dfbaE8faC545936693aC917d5E7563);

    /// @dev 레버리지 루프의 USDC → WETH 스왑 (0.05% 풀).
    /// @dev 스왑 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant UNI_FEE = 500;

    /// @dev 플래시 청산에 쓰는 USDC/WETH V2 페어. token0 = USDC, token1 = WETH.
    IUniswapV2Pair public constant UNI_V2_PAIR = IUniswapV2Pair(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc);

    uint256 public constant MANTISSA = 1e18;
    uint256 public constant BPS = 10_000;

    /// @dev 머지(PoS) 이후 블록은 12초 → 1년 = 2,628,000 블록.
    ///      cUSDC 금리 모델은 15초 블록 시절 값(2,102,400)을 갖고 있어 "모델이 생각하는 연이율" 과
    ///      실제 연이율이 다르다. 여기서는 실제 블록 수로 환산한다.
    uint256 public constant BLOCKS_PER_YEAR = 2_628_000;

    /// @notice 계정 요약. 모두 USD, 소수 18자리. 담보로 지정된(entered) 시장만 집계한다.
    struct Account {
        uint256 supplyValue; //  예치 가치 (담보계수 적용 전)
        uint256 borrowLimit; //  Σ 예치 가치 × 담보계수   ← 대출 한도이자 청산 기준
        uint256 debtValue; //    Σ 부채 가치
    }

    /// @dev 플래시 청산 진행 중 표시와 결과.
    bool private _flashActive;
    uint256 public lastSeizedCTokens;
    uint256 public lastFlashRepayWeth;
    uint256 public lastFlashProfitWeth;

    error CompoundError(uint256 code);
    error NotPair();
    error FlashNotActive();
    error NotProfitable(uint256 wethReceived, uint256 wethOwed);

    /// @dev cETH.redeem / WETH.withdraw 는 transfer(2300 gas)로 ETH 를 보낸다.
    ///      여기서 저장소를 쓰면 가스가 모자라 받기에 실패하므로 비워 둔다.
    receive() external payable {}

    /*//////////////////////////////////////////////////////////////
                          1. 예치 / 인출
    //////////////////////////////////////////////////////////////*/

    /// @notice 기초자산을 예치하고 cToken 을 받는다.
    /// @dev 받는 cToken = amount × 1e18 / exchangeRate.  cETH 는 계약이 가진 ETH 로 예치한다.
    function supply(address cToken, uint256 amount) external onlyOwner returns (uint256 minted) {
        minted = _supply(cToken, amount);
    }

    /// @notice cToken 수량을 지정해 인출한다.
    /// @return received 돌려받은 기초자산
    function redeem(address cToken, uint256 cTokenAmount) external onlyOwner returns (uint256 received) {
        uint256 before = _underlyingBalance(cToken);
        _check(ICToken(cToken).redeem(cTokenAmount));
        received = _underlyingBalance(cToken) - before;
    }

    /// @notice 기초자산 수량을 지정해 인출한다.
    /// @return burned 소각된 cToken
    function redeemUnderlying(address cToken, uint256 amount) external onlyOwner returns (uint256 burned) {
        uint256 before = ICToken(cToken).balanceOf(address(this));
        _check(ICToken(cToken).redeemUnderlying(amount));
        burned = before - ICToken(cToken).balanceOf(address(this));
    }

    /// @notice 예치금을 기초자산 단위로 (마지막 accrue 기준).
    function suppliedOf(address cToken) external view returns (uint256) {
        return ICToken(cToken).balanceOf(address(this)) * ICToken(cToken).exchangeRateStored() / MANTISSA;
    }

    /// @notice 환율을 공식으로 직접 계산한다.
    /// @dev exchangeRate = (현금 + 총대출 - 적립금) / cToken 총발행량
    ///      대출 이자가 쌓이면 총대출이 늘어 환율이 오른다. 그 일부(reserve factor)는 적립금으로 빠진다.
    function computeExchangeRate(address cToken) external view returns (uint256) {
        ICToken c = ICToken(cToken);
        return (c.getCash() + c.totalBorrows() - c.totalReserves()) * MANTISSA / c.totalSupply();
    }

    /*//////////////////////////////////////////////////////////////
                          2. 담보 지정
    //////////////////////////////////////////////////////////////*/

    /// @notice 예치한 시장을 담보로 지정한다. 이걸 하지 않으면 예치금으로 빌릴 수 없다.
    function enterMarket(address cToken) external onlyOwner {
        _enterMarket(cToken);
    }

    /// @notice 담보 지정을 해제한다. 해제하면 부채가 감당이 안 되는 경우 거부된다.
    function exitMarket(address cToken) external onlyOwner {
        _check(COMPTROLLER.exitMarket(cToken));
    }

    function isCollateral(address cToken) external view returns (bool) {
        return COMPTROLLER.checkMembership(address(this), cToken);
    }

    /*//////////////////////////////////////////////////////////////
                          3. 대출 / 상환
    //////////////////////////////////////////////////////////////*/

    /// @notice 빌린다. 한도 = Σ(담보 예치가치 × 담보계수) - 기존 부채.
    /// @dev 빌리는 시장은 자동으로 assetsIn 에 추가된다 (부채도 계정 계산에 들어가야 하므로).
    function borrow(address cToken, uint256 amount) external onlyOwner {
        _check(ICToken(cToken).borrow(amount));
    }

    /// @notice 갚는다. type(uint256).max 이면 이자를 포함한 전액.
    function repay(address cToken, uint256 amount) external onlyOwner returns (uint256 repaid) {
        uint256 owed = ICToken(cToken).borrowBalanceCurrent(address(this));
        repaid = amount > owed ? owed : amount;

        if (cToken == address(CETH)) {
            CETH.repayBorrow{value: repaid}();
        } else {
            _safeApprove(ICErc20(cToken).underlying(), cToken, repaid);
            _check(ICErc20(cToken).repayBorrow(repaid));
        }
    }

    /// @notice 이 계약의 부채 (마지막 accrue 기준, 기초자산 단위).
    /// @dev 부채 = 원금 × 현재 borrowIndex / 빌릴 당시 borrowIndex
    function debtOf(address cToken) external view returns (uint256) {
        return ICToken(cToken).borrowBalanceStored(address(this));
    }

    /*//////////////////////////////////////////////////////////////
                          4. 계정 유동성
    //////////////////////////////////////////////////////////////*/

    /// @notice Comptroller 가 계산한 여유 한도(liquidity)와 부족분(shortfall).
    function accountLiquidity() public view returns (uint256 liquidity, uint256 shortfall) {
        uint256 err;
        (err, liquidity, shortfall) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);
    }

    /// @notice 담보 시장별 스냅샷으로 계정 가치를 직접 집계한다.
    /// @dev 시장 i 마다
    ///        예치가치 = cToken잔고 × 환율 × 가격
    ///        한도   += 예치가치 × 담보계수
    ///        부채   += 부채잔고 × 가격
    function accountData() public view returns (Account memory a) {
        address[] memory assets = COMPTROLLER.getAssetsIn(address(this));
        ICompoundOracle oracle = ICompoundOracle(COMPTROLLER.oracle());

        for (uint256 i = 0; i < assets.length; i++) {
            (uint256 err, uint256 cBal, uint256 borrowBal, uint256 exRate) =
                ICToken(assets[i]).getAccountSnapshot(address(this));
            _check(err);

            uint256 price = oracle.getUnderlyingPrice(assets[i]);
            (, uint256 cf,) = COMPTROLLER.markets(assets[i]);

            uint256 value = cBal * exRate / MANTISSA * price / MANTISSA;
            a.supplyValue += value;
            a.borrowLimit += value * cf / MANTISSA;
            a.debtValue += borrowBal * price / MANTISSA;
        }
    }

    /// @notice accountData 로 계산한 liquidity / shortfall. Comptroller 결과와 같아야 한다.
    function computeAccountLiquidity() external view returns (uint256 liquidity, uint256 shortfall) {
        Account memory a = accountData();
        if (a.borrowLimit >= a.debtValue) liquidity = a.borrowLimit - a.debtValue;
        else shortfall = a.debtValue - a.borrowLimit;
    }

    /// @notice Aave 식으로 표현한 건강도. 한도 / 부채, 1e18 미만이면 청산 대상.
    /// @dev Compound 에는 이런 값이 없다. 담보계수 하나가 대출 한도이자 청산 기준이므로
    ///      한도까지 빌리면 정확히 1.0 이다 (Aave 는 LTV < LT 라서 1 보다 크다).
    function healthFactor() external view returns (uint256) {
        Account memory a = accountData();
        if (a.debtValue == 0) return type(uint256).max;
        return a.borrowLimit * MANTISSA / a.debtValue;
    }

    /// @notice 지금 더 빌릴 수 있는 기초자산 수량.
    function maxBorrow(address cToken) public view returns (uint256) {
        (uint256 liquidity,) = accountLiquidity();
        return liquidity * MANTISSA / _price(cToken);
    }

    /*//////////////////////////////////////////////////////////////
                              5. 금리 모델
    //////////////////////////////////////////////////////////////*/

    /// @notice 이용률. U = 총대출 / (현금 + 총대출 - 적립금),  1e18 = 100%
    function utilization(address cToken) public view returns (uint256) {
        ICToken c = ICToken(cToken);
        uint256 borrows = c.totalBorrows();
        if (borrows == 0) return 0;
        return borrows * MANTISSA / (c.getCash() + borrows - c.totalReserves());
    }

    /// @notice Jump Rate 모델의 대출금리(블록당)를 직접 계산한다.
    /// @dev U ≤ kink :  base + U·multiplier
    ///      U > kink :  base + kink·multiplier + (U - kink)·jump
    ///      kink(80%) 를 넘으면 기울기가 jump 로 바뀌어 금리가 가파르게 오른다.
    ///      → 예치를 끌어들이고 대출을 억제해 현금이 바닥나지 않게 한다.
    function computeBorrowRate(address cToken) public view returns (uint256) {
        IJumpRateModel m = IJumpRateModel(ICToken(cToken).interestRateModel());
        uint256 u = utilization(cToken);
        uint256 kink = m.kink();
        uint256 base = m.baseRatePerBlock();
        uint256 mult = m.multiplierPerBlock();

        if (u <= kink) return u * mult / MANTISSA + base;
        uint256 normalRate = kink * mult / MANTISSA + base;
        return (u - kink) * m.jumpMultiplierPerBlock() / MANTISSA + normalRate;
    }

    /// @notice 예치금리(블록당)를 직접 계산한다.
    /// @dev 예치자에게 가는 이자 = 대출 이자 × (1 - reserve factor) 를 전체 예치금에 나눈 것.
    ///        supplyRate = borrowRate × (1 - RF) × U
    ///      reserve factor 가 100% 이면 이자가 전부 적립금으로 가서 예치금리는 0 이다.
    function computeSupplyRate(address cToken) external view returns (uint256) {
        uint256 oneMinusRf = MANTISSA - ICToken(cToken).reserveFactorMantissa();
        uint256 rateToPool = computeBorrowRate(cToken) * oneMinusRf / MANTISSA;
        return utilization(cToken) * rateToPool / MANTISSA;
    }

    /// @notice 블록당 이율 → 연이율(bps, 단리 환산).
    function toAprBps(uint256 ratePerBlock) external pure returns (uint256) {
        return ratePerBlock * BLOCKS_PER_YEAR * BPS / MANTISSA;
    }

    /*//////////////////////////////////////////////////////////////
                              6. 레버리지
    //////////////////////////////////////////////////////////////*/

    /// @notice ETH 롱 레버리지 루프.
    /// @dev 한 바퀴:
    ///        ① 남은 한도의 borrowBps 만큼 USDC 를 빌린다
    ///        ② USDC 를 Uniswap V3 에서 WETH 로 바꾸고 ETH 로 푼다 (cETH 는 네이티브 ETH 만 받는다)
    ///        ③ 그 ETH 를 다시 cETH 에 예치한다
    ///      이론상 상한은 1 / (1 - 담보계수). 담보계수 82.5% 면 약 5.7배.
    function leverageLoop(uint256 initialEth, uint256 loops, uint256 borrowBps)
        external
        onlyOwner
        returns (uint256 totalEthSupplied, uint256 totalUsdcBorrowed)
    {
        _enterMarket(address(CETH));
        _supply(address(CETH), initialEth);
        totalEthSupplied = initialEth;

        for (uint256 i = 0; i < loops; i++) {
            uint256 usdcToBorrow = maxBorrow(address(CUSDC)) * borrowBps / BPS;
            if (usdcToBorrow == 0) break;

            _check(CUSDC.borrow(usdcToBorrow));
            uint256 wethOut = _swapExactIn(Tokens.USDC, Tokens.WETH, usdcToBorrow);
            IWETH(Tokens.WETH).withdraw(wethOut);
            _supply(address(CETH), wethOut);

            totalUsdcBorrowed += usdcToBorrow;
            totalEthSupplied += wethOut;
        }
    }

    /// @notice 레버리지 배수 (1e18 = 1배). 예치가치 / 순자산.
    function leverage() external view returns (uint256) {
        Account memory a = accountData();
        return a.supplyValue * MANTISSA / (a.supplyValue - a.debtValue);
    }

    /// @notice 순자산 = 예치가치 - 부채 (USD, 18자리).
    function equity() external view returns (uint256) {
        Account memory a = accountData();
        return a.supplyValue - a.debtValue;
    }

    /*//////////////////////////////////////////////////////////////
                               7. 청산
    //////////////////////////////////////////////////////////////*/

    /// @notice shortfall > 0 인 borrower 의 부채를 대신 갚고 담보 cToken 을 받는다.
    /// @dev 받는 담보 cToken = 갚은 양 × 가격(부채) × 청산 인센티브(1.08) / (가격(담보) × 담보 환율)
    ///      한 번에 갚을 수 있는 양은 부채 × close factor(50%) 까지.
    ///      받는 것은 기초자산이 아니라 cToken 이다. 기초자산이 필요하면 redeem 해야 한다.
    function liquidate(address borrower, address cTokenBorrowed, uint256 repayAmount, address cTokenCollateral)
        external
        onlyOwner
        returns (uint256 seizedCTokens)
    {
        seizedCTokens = _liquidate(borrower, ICErc20(cTokenBorrowed), repayAmount, cTokenCollateral);
    }

    /// @notice 지금 한 번에 청산할 수 있는 최대 상환액 (이자 반영 후).
    function maxRepay(address borrower, address cTokenBorrowed) external returns (uint256) {
        return ICToken(cTokenBorrowed).borrowBalanceCurrent(borrower) * COMPTROLLER.closeFactorMantissa()
            / MANTISSA;
    }

    /*//////////////////////////////////////////////////////////////
                     8. 플래시 청산 (자기 자본 0)
    //////////////////////////////////////////////////////////////*/

    /// @notice Uniswap V2 에서 USDC 를 플래시로 빌려 청산하고, 받은 담보(ETH)로 페어에 갚는다.
    /// @dev 흐름
    ///        ① pair.swap(repayUsdc, 0, this, data)   — USDC 는 token0 이므로 amount0Out
    ///        ② 콜백: USDC 로 liquidateBorrow → cETH 를 받는다
    ///        ③ cETH redeem → ETH → WETH
    ///        ④ 페어에 WETH 로 상환. 다른 토큰으로 갚으므로 필요량 = getAmountIn(빌린 USDC)
    ///        ⑤ 남는 WETH 가 이익
    ///      이익 ≈ 청산 인센티브 8% - 스왑 수수료 0.3% - 가격 영향 - (오라클가 vs 시장가 차이)
    function flashLiquidate(address borrower, uint256 repayUsdc) external onlyOwner returns (uint256 profitWeth) {
        _flashActive = true;
        UNI_V2_PAIR.swap(repayUsdc, 0, address(this), abi.encode(borrower));
        _flashActive = false;

        profitWeth = lastFlashProfitWeth;
    }

    function uniswapV2Call(address sender, uint256 amount0, uint256, bytes calldata data) external override {
        if (msg.sender != address(UNI_V2_PAIR)) revert NotPair();
        if (sender != address(this) || !_flashActive) revert FlashNotActive();

        address borrower = abi.decode(data, (address));

        // ② 빌린 USDC 로 청산
        uint256 seized = _liquidate(borrower, CUSDC, amount0, address(CETH));

        // ③ 받은 cETH → ETH → WETH
        uint256 ethBefore = address(this).balance;
        _check(CETH.redeem(seized));
        uint256 ethGot = address(this).balance - ethBefore;
        IWETH(Tokens.WETH).deposit{value: ethGot}();

        // ④ WETH 로 상환. 콜백 안에서 getReserves 는 아직 스왑 전 준비금을 돌려준다.
        (uint112 reserveUsdc, uint112 reserveWeth,) = UNI_V2_PAIR.getReserves();
        uint256 owed = _getAmountIn(amount0, reserveWeth, reserveUsdc);
        if (ethGot < owed) revert NotProfitable(ethGot, owed);
        _safeTransfer(Tokens.WETH, address(UNI_V2_PAIR), owed);

        // ⑤ 기록
        lastSeizedCTokens = seized;
        lastFlashRepayWeth = owed;
        lastFlashProfitWeth = ethGot - owed;
    }

    /*//////////////////////////////////////////////////////////////
                              관리 / 내부 함수
    //////////////////////////////////////////////////////////////*/

    function sweepEth(address payable to, uint256 amount) external onlyOwner {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @dev 옛 cToken 과 Comptroller 는 실패해도 revert 하지 않는다. 0 이 아닌 코드는 모두 실패다.
    function _check(uint256 err) internal pure {
        if (err != 0) revert CompoundError(err);
    }

    function _supply(address cToken, uint256 amount) internal returns (uint256 minted) {
        uint256 before = ICToken(cToken).balanceOf(address(this));
        if (cToken == address(CETH)) {
            CETH.mint{value: amount}(); // 실패 시 문자열로 revert
        } else {
            _safeApprove(ICErc20(cToken).underlying(), cToken, amount);
            _check(ICErc20(cToken).mint(amount));
        }
        minted = ICToken(cToken).balanceOf(address(this)) - before;
    }

    function _enterMarket(address cToken) internal {
        address[] memory markets = new address[](1);
        markets[0] = cToken;
        _check(COMPTROLLER.enterMarkets(markets)[0]);
    }

    function _liquidate(address borrower, ICErc20 cTokenBorrowed, uint256 repayAmount, address cTokenCollateral)
        internal
        returns (uint256 seized)
    {
        _safeApprove(cTokenBorrowed.underlying(), address(cTokenBorrowed), repayAmount);
        uint256 before = ICToken(cTokenCollateral).balanceOf(address(this));
        _check(cTokenBorrowed.liquidateBorrow(borrower, repayAmount, cTokenCollateral));
        seized = ICToken(cTokenCollateral).balanceOf(address(this)) - before;
    }

    function _underlyingBalance(address cToken) internal view returns (uint256) {
        if (cToken == address(CETH)) return address(this).balance;
        return _balanceOf(ICErc20(cToken).underlying());
    }

    function _price(address cToken) internal view returns (uint256) {
        return ICompoundOracle(COMPTROLLER.oracle()).getUnderlyingPrice(cToken);
    }

    /// @dev UniswapV2Library.getAmountIn 과 같은 식.
    function _getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        internal
        pure
        returns (uint256)
    {
        return reserveIn * amountOut * 1000 / ((reserveOut - amountOut) * 997) + 1;
    }

    /// @dev single-hop 스왑. 공유 믹스인에 위임한다(minOut=0 은 데모 단순화).
    function _swapExactIn(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256) {
        return _swapV3ExactIn(tokenIn, tokenOut, UNI_FEE, amountIn, 0);
    }
}
