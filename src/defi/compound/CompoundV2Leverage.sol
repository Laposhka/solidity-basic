// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DeFiBase, Tokens} from "../common/DeFiBase.sol";
import {
    ICToken,
    ICEther,
    IComptroller,
    ICompoundOracle,
    IWETH
} from "../interfaces/ICompoundV2.sol";
import {IUniswapV2Pair, IUniswapV2Callee} from "../interfaces/IUniswapV2.sol";

/// @title CompoundV2Leverage
/// @notice 초기자금(ETH)으로 Compound V2 에서 ETH 3배 레버리지 포지션을 만든다.
///         AaveV3Leverage (src/real/AaveV3Leverage.sol) 의 Compound V2 판이다.
///
///         3배 = 담보가 자기자금의 3배.  2 ETH 로 시작하면
///           담보 6 ETH,  부채 4 ETH,  순자산 2 ETH  →  6 / 2 = 3배
///
///         두 가지 방법을 제공한다.
///           1. openLeverageWithFlash — 플래시로 4 ETH 를 먼저 빌려 한 번에 6 ETH 를 담보로 넣는다.
///           2. openLeverageWithLoop  — "빌리기 → 다시 담보로 넣기" 를 여러 번 반복해 6 ETH 까지 키운다.
///
/// @dev Aave V3 판과 다른 점
///      - **같은 cETH 시장에 예치하고 같은 시장에서 빌린다.** Compound V2 는 이를 허용한다.
///        담보와 부채가 모두 ETH 라 ETH 가격이 움직여도 건강도(HF)는 변하지 않는다.
///          HF = 담보 × 담보계수(82.5%) / 부채 = 6 × 0.825 / 4 = 1.2375
///        이론상 최대 레버리지는 1 / (1 - 0.825) ≈ 5.71배이고, 3배는 그 안에 있다.
///      - **Compound 에는 플래시론이 없다.** Uniswap V2 USDC/WETH 페어의 플래시 스왑으로 WETH 를 빌린다.
///        같은 토큰으로 갚으므로 수수료는 3/997 ≈ 0.3009% (Aave 플래시론 0.05% 보다 비싸다).
///      - **cETH 는 네이티브 ETH 만 받는다.** 플래시로 받은 WETH 는 풀고(withdraw), 갚을 때는 다시 감싼다(deposit).
///      - **enterMarkets 를 해야 예치금이 담보가 된다.** 첫 예치 전에 호출한다.
///      - **옛 cToken 은 실패해도 revert 하지 않는다.** borrow 와 enterMarkets 의 반환 코드를 _check 로 확인한다.
///      - cETH 의 reserve factor 가 100% 라 예치금리가 0 이다. 담보는 늘지 않고 부채 이자만 쌓이므로
///        시간이 지나면 가격과 무관하게 HF 가 떨어진다.
contract CompoundV2Leverage is DeFiBase, IUniswapV2Callee {
    IComptroller public constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    ICEther public constant CETH = ICEther(0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5);

    /// @dev 플래시 스왑에 쓰는 USDC/WETH V2 페어. token0 = USDC, token1 = WETH.
    IUniswapV2Pair public constant UNI_V2_PAIR =
        IUniswapV2Pair(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc);

    uint256 public constant MANTISSA = 1e18;
    uint256 public constant BPS = 10_000;

    uint256 public constant TARGET_MULTIPLE = 3;

    /// @dev 루프 한 바퀴마다 남은 대출 한도의 95% 를 빌린다. 100% 를 빌리면 HF = 1.0 이 되어
    ///      다음 블록 이자만으로 청산 대상이 된다 (Compound 는 대출 한도 = 청산 기준).
    uint256 public constant LOOP_BORROW_BPS = 9_500;

    bool private _flashActive;

    error ZeroAmount();
    error ZeroLoops();
    error NotPair();
    error FlashNotActive();
    error NotEnoughCollateral();
    error NotHealthy();
    error LeverageNotReached();
    error CompoundError(uint256 code);

    /// @notice 계정 요약. 가치는 모두 USD, 소수 18자리.
    struct AccountData {
        uint256 collateralValue; // 담보 가치 (담보계수 적용 전)
        uint256 borrowLimit; //     담보 가치 × 담보계수  ← 대출 한도이자 청산 기준
        uint256 debtValue; //       부채 가치
        uint256 liquidity; //       더 빌릴 수 있는 가치 (borrowLimit - debtValue)
        uint256 shortfall; //       부족분. 0 보다 크면 청산 대상
        uint256 healthFactor; //    borrowLimit / debtValue (1e18 = 1.0)
    }

    /// @dev WETH.withdraw, cETH.borrow 는 transfer(2300 gas)로 ETH 를 보낸다. 반드시 비워 둔다.
    receive() external payable {}

    /*//////////////////////////////////////////////////////////////
                    1. 플래시 스왑으로 한 번에 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice 보낸 ETH 의 3배를 담보로 넣고 2배(+ 플래시 수수료)를 빌린다.
    /// @dev 흐름
    ///        ① pair.swap(0, 4 WETH, this, data)       — WETH 는 token1 이므로 amount1Out
    ///        ② 콜백: WETH → ETH 로 풀고, 자기자금 2 ETH 와 합쳐 6 ETH 를 cETH 에 예치
    ///        ③ 플래시 상환액 (4 × 1000/997 + 1 wei) 만큼 ETH 를 cETH 에서 빌린다
    ///        ④ ETH → WETH 로 감싸 페어에 갚는다
    ///        ⑤ swap 이 끝난 뒤 HF 가 하한 아래면 전부 되돌린다
    function openLeverageWithFlash(uint256 minHealthFactor) external payable onlyOwner {
        if (msg.value == 0) revert ZeroAmount();

        // 담보를 자기자금의 3배로 만들려면 자기자금의 2배를 더 빌려와야 한다.
        uint256 flashAmount = msg.value * (TARGET_MULTIPLE - 1);

        _flashActive = true;
        UNI_V2_PAIR.swap(0, flashAmount, address(this), abi.encode(msg.value));
        _flashActive = false;

        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
    }

    /// @dev 페어가 WETH 를 보낸 직후 호출한다. 함수가 끝나면 페어가 k 를 검사하므로 그 전에 갚아야 한다.
    function uniswapV2Call(address sender, uint256, uint256 amount1, bytes calldata data)
        external
        override
    {
        // 아무나 이 함수를 부르거나, 남이 시작한 스왑의 수신자로 우리를 지정하지 못하게 막는다.
        if (msg.sender != address(UNI_V2_PAIR)) revert NotPair();
        if (sender != address(this) || !_flashActive) revert FlashNotActive();

        uint256 ownFunds = abi.decode(data, (uint256));

        // ② 빌린 WETH 를 ETH 로 풀고, 자기자금과 합쳐 전부 담보로 넣는다.
        IWETH(Tokens.WETH).withdraw(amount1);
        _enterMarket();
        CETH.mint{value: ownFunds + amount1}(); // 실패하면 문자열로 revert

        // ③ 플래시를 갚을 만큼 ETH 를 빌린다.
        uint256 repayAmount = flashRepayAmount(amount1);
        if (availableBorrowEth() < repayAmount) revert NotEnoughCollateral();
        _check(CETH.borrow(repayAmount));

        // ④ WETH 로 감싸 페어에 갚는다.
        IWETH(Tokens.WETH).deposit{value: repayAmount}();
        _safeTransfer(Tokens.WETH, address(UNI_V2_PAIR), repayAmount);
    }

    /// @notice Uniswap V2 플래시 스왑을 같은 토큰으로 갚을 때의 상환액.
    /// @dev (x - out + repay)·1000 - repay·3 ≥ x·1000   →   repay ≥ out · 1000 / 997
    ///      나눗셈 내림을 보정하려고 1 wei 를 더한다.
    function flashRepayAmount(uint256 amount) public pure returns (uint256) {
        return amount * 1000 / 997 + 1;
    }

    /*//////////////////////////////////////////////////////////////
                        2. 루프로 3배 만들기
    //////////////////////////////////////////////////////////////*/

    /// @notice "빌리기 → 다시 담보로 넣기" 를 반복해 담보를 보낸 ETH 의 3배로 만든다.
    /// @dev 한 바퀴마다 남은 대출 한도의 95% 를 빌린다. 목표를 넘으면 모자란 만큼만 빌린다.
    ///      2 ETH, 담보계수 82.5% 기준 담보: 2 → 3.57 → 4.87 → 5.96 → 6.00 (4바퀴)
    ///      maxLoops 안에 3배에 닿지 못하면 LeverageNotReached 로 전부 되돌린다.
    function openLeverageWithLoop(uint256 minHealthFactor, uint256 maxLoops)
        external
        payable
        onlyOwner
    {
        if (msg.value == 0) revert ZeroAmount();
        if (maxLoops == 0) revert ZeroLoops();

        _enterMarket();
        CETH.mint{value: msg.value}();

        uint256 totalAmount = msg.value; // 지금까지 담보로 넣은 ETH
        uint256 targetAmount = msg.value * TARGET_MULTIPLE;

        for (uint256 i = 0; i < maxLoops; ++i) {
            if (totalAmount >= targetAmount) break;

            uint256 borrowAmount = availableBorrowEth() * LOOP_BORROW_BPS / BPS;
            if (totalAmount + borrowAmount > targetAmount) {
                borrowAmount = targetAmount - totalAmount;
            }

            _check(CETH.borrow(borrowAmount));
            CETH.mint{value: borrowAmount}();
            totalAmount += borrowAmount;
        }

        if (totalAmount < targetAmount) revert LeverageNotReached();
        if (accountData().healthFactor < minHealthFactor) revert NotHealthy();
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    /// @notice 현재 포지션. 마지막 accrueInterest 시점 기준이다.
    /// @return suppliedEth     담보로 들어간 ETH (cETH 잔고 × 환율)
    /// @return debtEth         빌린 ETH (이자 포함)
    /// @return collateralValue 담보 가치 (USD, 18자리)
    /// @return debtValue       부채 가치 (USD, 18자리)
    /// @return healthFactor    건강도 (1e18 = 1.0)
    function position()
        external
        view
        returns (
            uint256 suppliedEth,
            uint256 debtEth,
            uint256 collateralValue,
            uint256 debtValue,
            uint256 healthFactor
        )
    {
        (suppliedEth, debtEth) = _balances();
        AccountData memory d = accountData();
        (collateralValue, debtValue, healthFactor) =
        (d.collateralValue, d.debtValue, d.healthFactor);
    }

    /// @notice 계정 요약.
    /// @dev Comptroller 는 차이값(liquidity, shortfall)만 돌려준다. 담보계수·반올림 처리는 프로토콜 값을
    ///      그대로 쓰기 위해 부채만 직접 계산하고 한도는 거꾸로 구한다.
    ///        borrowLimit = debtValue + liquidity - shortfall
    function accountData() public view returns (AccountData memory d) {
        uint256 err;
        (err, d.liquidity, d.shortfall) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);

        (uint256 suppliedEth, uint256 debtEth) = _balances();
        uint256 price = _ethPrice();
        d.collateralValue = suppliedEth * price / MANTISSA;
        d.debtValue = debtEth * price / MANTISSA;
        d.borrowLimit = d.debtValue + d.liquidity - d.shortfall;
        d.healthFactor =
            d.debtValue == 0 ? type(uint256).max : d.borrowLimit * MANTISSA / d.debtValue;
    }

    /// @notice 지금 더 빌릴 수 있는 ETH.
    function availableBorrowEth() public view returns (uint256) {
        (uint256 err, uint256 liquidity,) = COMPTROLLER.getAccountLiquidity(address(this));
        _check(err);
        return liquidity * MANTISSA / _ethPrice();
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    /// @dev 옛 cToken 과 Comptroller 는 실패해도 revert 하지 않는다. 0 이 아닌 코드는 모두 실패다.
    function _check(uint256 err) internal pure {
        if (err != 0) revert CompoundError(err);
    }

    /// @dev 이미 들어가 있으면 Comptroller 가 그냥 성공(0)을 돌려준다.
    function _enterMarket() internal {
        address[] memory markets = new address[](1);
        markets[0] = address(CETH);
        _check(COMPTROLLER.enterMarkets(markets)[0]);
    }

    /// @dev 예치 ETH = cETH 잔고 × 환율 / 1e18.  부채 = 원금 × borrowIndex / 빌릴 당시 index.
    function _balances() internal view returns (uint256 suppliedEth, uint256 debtEth) {
        (uint256 err, uint256 cBal, uint256 borrowBal, uint256 exRate) =
            CETH.getAccountSnapshot(address(this));
        _check(err);
        suppliedEth = cBal * exRate / MANTISSA;
        debtEth = borrowBal;
    }

    /// @dev ETH 가격. USD × 1e18 (ETH 는 소수 18자리이므로 배율 1e(36-18)).
    function _ethPrice() internal view returns (uint256) {
        return ICompoundOracle(COMPTROLLER.oracle()).getUnderlyingPrice(address(CETH));
    }
}
