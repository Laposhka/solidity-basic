// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////
                            AAVE V3
//////////////////////////////////////////////////////////////*/

/// @notice Aave V3 Pool. 금액 단위는 각 토큰의 소수점, 계정 합계는 USD(소수 8자리).
interface IAaveV3Pool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /// @param interestRateMode 2 = 변동금리 (V3.2 이후 고정금리는 폐지됨)
    function borrow(
        address asset,
        uint256 amount,
        uint256 interestRateMode,
        uint16 referralCode,
        address onBehalfOf
    ) external;

    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);

    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );

    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;

    function flashLoanSimple(
        address receiverAddress,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;

    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
}

/// @notice Aave V3 데이터 조회용 보조 계약.
interface IAaveV3DataProvider {
    function getReserveData(address asset)
        external
        view
        returns (
            uint256 unbacked,
            uint256 accruedToTreasuryScaled,
            uint256 totalAToken,
            uint256 totalStableDebt,
            uint256 totalVariableDebt,
            uint256 liquidityRate,
            uint256 variableBorrowRate,
            uint256 stableBorrowRate,
            uint256 averageStableBorrowRate,
            uint256 liquidityIndex,
            uint256 variableBorrowIndex,
            uint40 lastUpdateTimestamp
        );

    function getReserveTokensAddresses(address asset)
        external
        view
        returns (
            address aTokenAddress,
            address stableDebtTokenAddress,
            address variableDebtTokenAddress
        );

    function getReserveConfigurationData(address asset)
        external
        view
        returns (
            uint256 decimals,
            uint256 ltv,
            uint256 liquidationThreshold,
            uint256 liquidationBonus,
            uint256 reserveFactor,
            bool usageAsCollateralEnabled,
            bool borrowingEnabled,
            bool stableBorrowRateEnabled,
            bool isActive,
            bool isFrozen
        );
}

/// @notice 플래시론 수신자 (V3 flashLoanSimple).
interface IFlashLoanSimpleReceiver {
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external returns (bool);
}

/// @notice V2/V3 공통 가격 오라클. V3 는 USD(8자리), V2 는 ETH(wei) 단위로 돌려준다.
interface IAaveOracle {
    function getAssetPrice(address asset) external view returns (uint256);
}

/*//////////////////////////////////////////////////////////////
                            AAVE V2
//////////////////////////////////////////////////////////////*/

/// @notice Aave V2 LendingPool. 계정 합계는 ETH(wei) 단위.
interface IAaveV2LendingPool {
    function deposit(address asset, uint256 amount, address onBehalfOf, uint16 referralCode)
        external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /// @param interestRateMode 1 = 고정금리, 2 = 변동금리
    function borrow(
        address asset,
        uint256 amount,
        uint256 interestRateMode,
        uint16 referralCode,
        address onBehalfOf
    ) external;

    function repay(address asset, uint256 amount, uint256 rateMode, address onBehalfOf)
        external
        returns (uint256);

    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralETH,
            uint256 totalDebtETH,
            uint256 availableBorrowsETH,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );

    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;

    /// @notice 여러 자산을 한 번에 빌려 주고, 같은 트랜잭션 안에서 돌려받는다.
    /// @param modes 자산마다 하나. 콜백이 끝난 뒤 무엇을 할지 정한다.
    ///              0 = 원금 + 수수료를 돌려받는다 (일반 플래시론)
    ///              1 = 고정금리 부채로 남긴다, 2 = 변동금리 부채로 남긴다 (수수료 없음, 담보 필요)
    /// @param onBehalfOf mode 1·2 일 때 부채를 질 계정
    function flashLoan(
        address receiverAddress,
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata modes,
        address onBehalfOf,
        bytes calldata params,
        uint16 referralCode
    ) external;

    /// @notice 플래시론 수수료 (bps). 메인넷 V2 는 9 = 0.09%.
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint256);
}

/// @notice V2 플래시론 수신자. V3 의 flashLoanSimple 과 달리 자산을 배열로 받는다.
interface IAaveV2FlashLoanReceiver {
    /// @param premiums  자산별 수수료. mode 1·2 인 자산은 실제로 걷히지 않는다.
    /// @param initiator flashLoan 을 호출한 주소
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address initiator,
        bytes calldata params
    ) external returns (bool);
}

interface IAaveV2DataProvider {
    function getReserveData(address asset)
        external
        view
        returns (
            uint256 availableLiquidity,
            uint256 totalStableDebt,
            uint256 totalVariableDebt,
            uint256 liquidityRate,
            uint256 variableBorrowRate,
            uint256 stableBorrowRate,
            uint256 averageStableBorrowRate,
            uint256 liquidityIndex,
            uint256 variableBorrowIndex,
            uint40 lastUpdateTimestamp
        );

    function getReserveTokensAddresses(address asset)
        external
        view
        returns (
            address aTokenAddress,
            address stableDebtTokenAddress,
            address variableDebtTokenAddress
        );

    function getReserveConfigurationData(address asset)
        external
        view
        returns (
            uint256 decimals,
            uint256 ltv,
            uint256 liquidationThreshold,
            uint256 liquidationBonus,
            uint256 reserveFactor,
            bool usageAsCollateralEnabled,
            bool borrowingEnabled,
            bool stableBorrowRateEnabled,
            bool isActive,
            bool isFrozen
        );
}

/// @notice V2 설정 계약. poolAdmin(거버넌스)만 호출할 수 있다.
interface IAaveV2Configurator {
    function freezeReserve(address asset) external;
    function unfreezeReserve(address asset) external;
    function enableBorrowingOnReserve(address asset, bool stableBorrowRateEnabled) external;
}
