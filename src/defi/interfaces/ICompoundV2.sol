// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////
                          COMPOUND V2
//////////////////////////////////////////////////////////////*/

/// @notice 모든 cToken 의 공통 부분 (CToken.sol).
/// @dev Compound V2 의 오래된 cToken(cUSDC, cETH 는 2019년 배포)은 실패해도 revert 하지 않고
///      **0 이 아닌 에러 코드를 반환**한다. 반환값을 확인하지 않으면 "실패했는데 성공한 줄 아는" 버그가 생긴다.
///      (최신 버전 cToken 은 custom error 로 revert 하지만, 메인넷의 주요 시장은 여전히 옛 코드다.)
///
///      단위
///      - cToken 은 소수 8자리.
///      - exchangeRate 는 "cToken 1개(1e8)당 기초자산" 을 1e18 배율로 표현한다.
///        기초자산 = cToken × exchangeRate / 1e18
///        그래서 소수 자리 수가 자산마다 다르다: 1e(18 - 8 + 기초자산 소수자리)
///      - 금리는 "블록당" 이율이다 (1e18 = 100%). Aave 처럼 초 단위가 아니다.
interface ICToken {
    // ERC20
    function balanceOf(address owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function decimals() external view returns (uint8);
    function transfer(address dst, uint256 amount) external returns (bool);

    // 상태 변경 — 반환값 0 이 성공
    function redeem(uint256 redeemTokens) external returns (uint256);
    function redeemUnderlying(uint256 redeemAmount) external returns (uint256);
    function borrow(uint256 borrowAmount) external returns (uint256);
    function accrueInterest() external returns (uint256);

    /// @dev 이자를 먼저 반영(accrueInterest)한 뒤의 값. 상태를 바꾸므로 view 가 아니다.
    function balanceOfUnderlying(address owner) external returns (uint256);
    function borrowBalanceCurrent(address account) external returns (uint256);
    function exchangeRateCurrent() external returns (uint256);

    /// @dev 마지막 accrueInterest 시점의 값.
    function borrowBalanceStored(address account) external view returns (uint256);
    function exchangeRateStored() external view returns (uint256);

    /// @return err, cTokenBalance, borrowBalance, exchangeRateMantissa
    function getAccountSnapshot(address account) external view returns (uint256, uint256, uint256, uint256);

    // 시장 상태
    function getCash() external view returns (uint256);
    function totalBorrows() external view returns (uint256);
    function totalReserves() external view returns (uint256);
    function reserveFactorMantissa() external view returns (uint256);
    function borrowIndex() external view returns (uint256);
    function accrualBlockNumber() external view returns (uint256);
    function borrowRatePerBlock() external view returns (uint256);
    function supplyRatePerBlock() external view returns (uint256);
    function interestRateModel() external view returns (address);

    // 관리자 (Timelock)
    function admin() external view returns (address);
    function _setReserveFactor(uint256 newReserveFactorMantissa) external returns (uint256);
}

/// @notice ERC20 기초자산을 쓰는 cToken (cUSDC, cDAI ...).
interface ICErc20 is ICToken {
    function underlying() external view returns (address);
    function mint(uint256 mintAmount) external returns (uint256);
    /// @param repayAmount type(uint256).max 이면 이자를 포함한 전액
    function repayBorrow(uint256 repayAmount) external returns (uint256);
    function repayBorrowBehalf(address borrower, uint256 repayAmount) external returns (uint256);
    function liquidateBorrow(address borrower, uint256 repayAmount, address cTokenCollateral)
        external
        returns (uint256);
}

/// @notice ETH 를 기초자산으로 쓰는 cToken. WETH 가 아니라 네이티브 ETH 를 msg.value 로 받는다.
/// @dev payable 함수(mint, repayBorrow, liquidateBorrow)는 실패하면 문자열로 revert 한다 (requireNoError).
///      redeem, redeemUnderlying, borrow 는 다른 cToken 처럼 에러 코드를 반환하므로 반드시 확인해야 한다.
///      ETH 를 돌려줄 때 transfer(2300 gas) 를 쓰므로, 받는 계약의 receive() 는 단순해야 한다.
interface ICEther is ICToken {
    function mint() external payable;
    function repayBorrow() external payable;
    function repayBorrowBehalf(address borrower) external payable;
    function liquidateBorrow(address borrower, address cTokenCollateral) external payable;
}

/// @notice 위험 관리자. 담보 지정, 대출 가능 여부, 청산 조건을 모두 여기서 판단한다.
interface IComptroller {
    /// @return 시장별 에러 코드 배열. 0 이 성공.
    function enterMarkets(address[] calldata cTokens) external returns (uint256[] memory);
    function exitMarket(address cToken) external returns (uint256);
    function getAssetsIn(address account) external view returns (address[] memory);
    function checkMembership(address account, address cToken) external view returns (bool);

    /// @notice 계정의 여유 한도와 부족분. 단위는 USD, 소수 18자리.
    /// @dev 둘 중 하나는 항상 0 이다. shortfall > 0 이면 청산 대상.
    ///      저장된(stored) 값으로 계산하므로 최신 이자를 반영하려면 먼저 accrueInterest 를 불러야 한다.
    /// @return err, liquidity, shortfall
    function getAccountLiquidity(address account) external view returns (uint256, uint256, uint256);

    function getHypotheticalAccountLiquidity(
        address account,
        address cTokenModify,
        uint256 redeemTokens,
        uint256 borrowAmount
    ) external view returns (uint256, uint256, uint256);

    /// @return isListed, collateralFactorMantissa, isComped
    function markets(address cToken) external view returns (bool, uint256, bool);

    function oracle() external view returns (address);
    function closeFactorMantissa() external view returns (uint256);
    function liquidationIncentiveMantissa() external view returns (uint256);

    /// @return err, seizeTokens  (담보 cToken 수량)
    function liquidateCalculateSeizeTokens(address cTokenBorrowed, address cTokenCollateral, uint256 repayAmount)
        external
        view
        returns (uint256, uint256);

    // 일시정지 / 한도
    function mintGuardianPaused(address cToken) external view returns (bool);
    function borrowGuardianPaused(address cToken) external view returns (bool);
    function borrowCaps(address cToken) external view returns (uint256);

    // 관리자 (Timelock). pauseGuardian 은 멈추기만, admin 은 멈추고 풀기 모두 가능.
    function admin() external view returns (address);
    function _setMintPaused(address cToken, bool state) external returns (bool);
    function _setBorrowPaused(address cToken, bool state) external returns (bool);
}

/// @notice Compound V2 가격 오라클.
/// @dev 반환값 = USD 가격 × 1e(36 - 기초자산 소수자리).
///      그래서 "기초자산 수량 × 가격 / 1e18" 이 항상 USD(소수 18자리)가 된다.
///        ETH  (18자리) → 1e18 배율.  2,141.45 USD = 2141.45e18
///        USDC ( 6자리) → 1e30 배율.  0.99977 USD = 0.99977e30
interface ICompoundOracle {
    function getUnderlyingPrice(address cToken) external view returns (uint256);
}

/// @notice Jump Rate 금리 모델 (레거시 형식: getBorrowRate 가 (err, rate) 두 값을 돌려준다).
/// @dev borrowRate = base + U·multiplier                          (U ≤ kink)
///                 = base + kink·multiplier + (U - kink)·jump     (U > kink)
interface IJumpRateModel {
    function baseRatePerBlock() external view returns (uint256);
    function multiplierPerBlock() external view returns (uint256);
    function jumpMultiplierPerBlock() external view returns (uint256);
    function kink() external view returns (uint256);
    function blocksPerYear() external view returns (uint256);
    function utilizationRate(uint256 cash, uint256 borrows, uint256 reserves) external view returns (uint256);
    function getBorrowRate(uint256 cash, uint256 borrows, uint256 reserves) external view returns (uint256, uint256);
}

/// @notice WETH. cETH 는 네이티브 ETH 를 쓰므로 Uniswap(WETH) 과 오갈 때 감싸고 푼다.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}
