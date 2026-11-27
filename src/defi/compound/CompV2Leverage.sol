// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ICEther, ICErc20, IComptroller, ICompoundOracle, IWETH} from "../interfaces/ICompoundV2.sol";
import {IAaveV3Pool, IFlashLoanSimpleReceiver} from "../interfaces/IAave.sol";
import {UniswapSwaps} from "../common/UniswapSwaps.sol";
import {FlashCallbackData, FlashAction} from "../common/FlashCallback.sol";

/// @title CompV2Leverage
/// @notice ETH 를 Compound V2 에 담보(cETH)로 넣고 DAI 를 빌려(cDAI) ETH 를 더 사는 "ETH 4배 롱" 포지션.
///         Aave V3 플래시론(DAI)으로 한 번에 열고 한 번에 닫는다.
///
///         4배 = 담보가 자기자금의 4배.  3 ETH 로 시작하면
///           담보 12 ETH,  부채 = 9 ETH 어치 DAI,  순자산 3 ETH
///         HF = 12 × 0.825(cETH 담보계수) / 9 ≈ 1.10  → ETH 가 약 9% 내리면 청산 대상이다.
///
/// @dev 스왑 경로 [수정]
///      Uniswap V3 의 DAI/WETH 0.05% 풀은 유동성이 얕아 9 ETH 어치를 바꾸면 2.75% 를 잃는다.
///      DAI → USDC (0.01%) → WETH (0.05%) 로 두 번 거치면 손실이 약 0.2% 로 준다.
///      (FORK_BLOCK 26,485,695 기준 견적.  0.3% 직통 풀은 -0.67%)
///
///      가격 보호 [수정]
///      스왑의 최소 수령액·최대 지불액을 Compound 오라클 환산액 ±1% 로 건다.
///      (기존: amountOutMinimum = 0 → 샌드위치 공격과 얕은 풀의 손실이 그대로 통과했다)
///
///      주석 표시
///        [수정] 동작이 틀렸거나 위험했던 곳
///        [개선] 동작은 하지만 다듬은 곳
contract CompV2Leverage is UniswapSwaps, IFlashLoanSimpleReceiver {
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);

    IComptroller public constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    ICEther public constant CETH = ICEther(0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5);
    ICErc20 public constant CDAI = ICErc20(0x5d3a536E4D6DbD6114cc1Ead35777bAB948E3643);

    // 라우터(UNI_V3_ROUTER)는 공유 믹스인 UniswapSwaps 가 제공한다.
    uint24 public constant FEE_DAI_USDC = 100; //  0.01%
    uint24 public constant FEE_USDC_WETH = 500; // 0.05%

    uint256 public constant MANTISSA = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 public constant TARGET_MULTIPLE = 4;
    /// @dev 오라클 환산액보다 1% 넘게 불리한 스왑은 되돌린다.
    uint256 public constant MAX_SLIPPAGE_BPS = 100;

    /// @notice 계정 요약. 가치는 모두 USD, 소수 18자리.
    struct AccountData {
        uint256 collateralValue; // 담보 가치 (담보계수 적용 전)
        uint256 borrowLimit; //     담보 가치 × 담보계수  ← 대출 한도이자 청산 기준
        uint256 debtValue; //       부채 가치
        uint256 liquidity; //       더 빌릴 수 있는 가치
        uint256 shortfall; //       부족분. 0 보다 크면 청산 대상
        uint256 healthFactor; //    borrowLimit / debtValue (1e18 = 1.0)
    }

    // 공유 FlashCallbackData 사용: primary = ownFunds(열 때 보낸 ETH, address(this).balance 대신 이 값만 담보로 넣는다).

    error ZeroAmount();
    error NotPool();
    error FlashNotActive();
    error WrongAsset(); // [개선] 기존에는 자산이 다를 때도 FlashNotActive 를 냈다.
    error NotHealthy();
    error NotEthSource();
    error EthTransferFailed();
    error CompoundError(uint256 code);

    event PositionOpened(uint256 ownFunds, uint256 collateralEth, uint256 debtDai);
    event PositionClosed(uint256 debtRepaid, uint256 ethReturned);

    /// @dev ETH 는 WETH.withdraw 와 cETH.redeem 에서만 받는다. 둘 다 transfer(2300 gas)로 보내므로
    ///      저장소를 건드리지 않는 비교만 한다.
    receive() external payable {
        if (msg.sender != WETH && msg.sender != address(CETH)) revert NotEthSource();
    }

    /*//////////////////////////////////////////////////////////////
                              열기 / 닫기
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 를 자기자금으로, 담보가 그 4배인 포지션을 한 번에 연다.
    /// @param minLiquidity 열고 난 뒤 남아야 하는 여유 한도 (USD, 18자리). 0 이면 검사하지 않는다.
    /// @dev ① DAI 플래시론 (자기자금 × 3 어치)
    ///      ② (콜백) DAI → USDC → WETH 스왑, ETH 로 풀어 자기자금과 함께 cETH 에 예치
    ///      ③ (콜백) 플래시론 원금 + 수수료(0.05%) 만큼 cDAI 에서 빌린다 → Aave 가 가져간다
    // [개선] 소유자 확인을 DeFiBase 의 onlyOwner 로.
    function openLeverage(uint256 minLiquidity) external payable onlyOwner {
        if (msg.value == 0) revert ZeroAmount();

        // [개선] 기존에는 msg.value 를 WETH 로 감쌌다가 콜백에서 다시 풀었다. ETH 그대로 두면 된다.
        uint256 borrowAmount = msg.value * (TARGET_MULTIPLE - 1) * _price(WETH) / _price(DAI);
        _flash(borrowAmount, FlashAction.OPEN, msg.value);

        if (accountData().liquidity < minLiquidity) revert NotHealthy();
        emit PositionOpened(msg.value, collateralEth(), debtDai());
    }

    /// @notice DAI 부채를 모두 갚고 담보를 모두 꺼내, 남은 ETH 를 소유자에게 보낸다.
    /// @return ethReturned 소유자에게 보낸 ETH
    function closeLeverage() external onlyOwner returns (uint256 ethReturned) {
        uint256 debt = CDAI.borrowBalanceCurrent(address(this));

        if (debt > 0) {
            _flash(debt, FlashAction.CLOSE, 0);
        } else {
            // [수정] 부채 없이 담보만 남은 경우. 기존에는 이 경우 담보가 계약에 갇혔다.
            uint256 cBal = CETH.balanceOf(address(this));
            if (cBal > 0) _check(CETH.redeem(cBal));
        }

        ethReturned = _sendAllToOwner();
        emit PositionClosed(debt, ethReturned);
    }

    /// @dev Aave Pool 이 플래시론 금액을 보낸 직후 호출한다.
    ///      함수가 끝나면 Pool 이 amount + premium 을 transferFrom 으로 가져간다.
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata data
    ) external override returns (bool) {
        // 아무나 이 함수를 부르거나, 남이 시작한 플래시론의 수신자로 우리를 지정하지 못하게 막는다.
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();
        if (asset != DAI) revert WrongAsset();

        FlashCallbackData memory decoded = abi.decode(data, (FlashCallbackData));
        uint256 repayAmount = amount + premium;

        if (decoded.action == FlashAction.OPEN) {
            _onOpen(amount, repayAmount, decoded.primary);
        } else {
            _onClose(amount, repayAmount);
        }

        _safeApprove(DAI, address(POOL), repayAmount);
        return true;
    }

    /// @dev 빌린 DAI 를 WETH 로 바꿔 ETH 로 풀고, 자기자금과 함께 담보로 넣은 뒤, 상환액만큼 DAI 를 빌린다.
    function _onOpen(uint256 amount, uint256 repayAmount, uint256 ownFunds) internal {
        // [수정] 최소 수령액을 오라클 환산액의 99% 로. (기존: 0)
        uint256 minOut = _oracleQuote(DAI, WETH, amount) * (BPS - MAX_SLIPPAGE_BPS) / BPS;
        uint256 wethOut = _swapExactIn(_path(), DAI, amount, minOut);

        IWETH(WETH).withdraw(wethOut);
        _enterMarket();
        CETH.mint{value: ownFunds + wethOut}(); // 실패하면 문자열로 revert

        _check(CDAI.borrow(repayAmount));
    }

    /// @dev 빌린 DAI 로 부채를 전액 갚고, 담보를 모두 꺼내, 플래시론 상환에 필요한 DAI 만큼만 ETH 를 판다.
    function _onClose(uint256 amount, uint256 repayAmount) internal {
        _safeApprove(DAI, address(CDAI), amount);
        _check(CDAI.repayBorrow(type(uint256).max)); // 이자 포함 전액
        _check(CETH.redeem(CETH.balanceOf(address(this))));

        // [수정] 기존에는 "오라클 환산액 + 1 wei" 만큼 exactInput 으로 팔았다.
        //        스왑 수수료와 가격 차이 때문에 받은 DAI 가 상환액보다 모자라면 Aave 가 회수에 실패하고,
        //        남으면 DAI 가 ETH 가 아닌 채로 소유자에게 갔다.
        //        exactOutput 으로 상환액을 정확히 받으면 둘 다 생기지 않는다. 남는 ETH 는 소유자에게 간다.
        uint256 maxIn = _oracleQuote(DAI, WETH, repayAmount) * (BPS + MAX_SLIPPAGE_BPS) / BPS;
        if (maxIn > address(this).balance) maxIn = address(this).balance; // 담보가 모자라면 스왑이 실패한다
        IWETH(WETH).deposit{value: maxIn}();
        _swapExactOut(_path(), repayAmount, maxIn);
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    /// @return cEth          cETH 잔고 (8자리)
    /// @return ethSupply     담보로 들어간 ETH
    /// @return debtDaiAmount 빌린 DAI (이자 포함, 18자리)
    /// @return liquidity     더 빌릴 수 있는 가치 (USD, 18자리)
    /// @return shortfall     부족분 (USD, 18자리). 0 보다 크면 청산 대상
    function position()
        external
        view
        returns (
            uint256 cEth,
            uint256 ethSupply,
            uint256 debtDaiAmount,
            uint256 liquidity,
            uint256 shortfall
        )
    {
        cEth = CETH.balanceOf(address(this));
        ethSupply = collateralEth();
        debtDaiAmount = debtDai();
        AccountData memory d = accountData();
        (liquidity, shortfall) = (d.liquidity, d.shortfall);
    }

    /// @notice 담보로 들어간 ETH = cETH 잔고 × 환율 / 1e18.
    function collateralEth() public view returns (uint256) {
        return CETH.balanceOf(address(this)) * CETH.exchangeRateStored() / MANTISSA;
    }

    /// @notice 빌린 DAI (이자 포함, 18자리).  [수정] 주석의 "6자리" 는 USDC 의 것이었다.
    function debtDai() public view returns (uint256) {
        return CDAI.borrowBalanceStored(address(this));
    }

    /// @notice 계정 요약. 한도는 Comptroller 의 liquidity 에서 역산한다 (borrowLimit = debt + liquidity - shortfall).
    function accountData() public view returns (AccountData memory d) {
        uint256 err;
        (err, d.liquidity, d.shortfall) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);

        d.collateralValue = collateralEth() * _price(WETH) / MANTISSA;
        d.debtValue = debtDai() * _price(DAI) / MANTISSA;
        d.borrowLimit = d.debtValue + d.liquidity - d.shortfall;
        d.healthFactor =
            d.debtValue == 0 ? type(uint256).max : d.borrowLimit * MANTISSA / d.debtValue;
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _flash(uint256 amount, FlashAction action, uint256 ownFunds) internal {
        bytes memory data = abi.encode(FlashCallbackData({action: action, primary: ownFunds, target: address(0)}));
        POOL.flashLoanSimple(address(this), DAI, amount, data, 0);
    }

    function _enterMarket() internal {
        address[] memory markets = new address[](1);
        markets[0] = address(CETH);
        _check(COMPTROLLER.enterMarkets(markets)[0]);
    }

    function _check(uint256 err) internal pure {
        if (err != 0) revert CompoundError(err);
    }

    /// @dev 계약의 WETH·ETH 전부를 ETH 로 소유자에게 보낸다. 남은 DAI 가 있으면 그대로 보낸다.
    function _sendAllToOwner() internal returns (uint256 amount) {
        uint256 wethBal = _balanceOf(WETH);
        if (wethBal > 0) IWETH(WETH).withdraw(wethBal);

        uint256 daiBal = _balanceOf(DAI);
        if (daiBal > 0) _safeTransfer(DAI, owner, daiBal);

        amount = address(this).balance;
        if (amount == 0) return 0;
        (bool ok,) = owner.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }

    /// @dev Compound 오라클 가격. USD × 1e(36 - 소수자리) 라서 "수량 × 가격 / 1e18" 이 항상 USD(18자리)다.
    function _price(address token) internal view returns (uint256) {
        address cToken = token == WETH ? address(CETH) : address(CDAI);
        return ICompoundOracle(COMPTROLLER.oracle()).getUnderlyingPrice(cToken);
    }

    /// @dev 오라클로 tokenIn amountIn 개가 tokenOut 몇 개인지. 가격에 소수자리가 반영돼 있어 비율만 곱한다.
    function _oracleQuote(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        view
        returns (uint256)
    {
        return amountIn * _price(tokenIn) / _price(tokenOut);
    }

    /// @dev DAI ─0.01%─ USDC ─0.05%─ WETH
    ///      열기(exactInput, DAI → WETH)는 "들어가는 → 나오는" 순서로,
    ///      닫기(exactOutput, WETH → DAI)는 거꾸로 "나오는 → 들어가는" 순서로 적으므로 두 경우 모두 같은 바이트다.
    function _path() internal pure returns (bytes memory) {
        return abi.encodePacked(DAI, FEE_DAI_USDC, USDC, FEE_USDC_WETH, WETH);
    }

    /// @dev deadline = block.timestamp 는 "이 트랜잭션 안에서" 라는 뜻이라 사실상 제한이 없다.
    ///      오래 대기한 트랜잭션은 minOut / maxIn / minLiquidity 로 막는다.
    /// @dev 다중 풀 exact-in. 공유 믹스인에 위임한다.
    function _swapExactIn(bytes memory path, address tokenIn, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256)
    {
        return _swapV3ExactInPath(path, tokenIn, amountIn, minOut);
    }

    /// @dev WETH 를 최대 maxIn 까지 내고 DAI 를 amountOut 만큼 정확히 받는다(공유 믹스인에 위임).
    function _swapExactOut(bytes memory path, uint256 amountOut, uint256 maxIn)
        internal
        returns (uint256 amountIn)
    {
        amountIn = _swapV3ExactOutPath(path, WETH, amountOut, maxIn);
    }
}
