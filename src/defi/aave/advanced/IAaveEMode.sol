// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Aave V3 (3.2 이후) eMode 관련 함수만 모은 인터페이스.
/// @dev 3.2 부터 eMode 정보가 담보 설정(LTV, 청산기준, 보너스)과 자산 비트맵으로 나뉘었다.
interface IAaveV3PoolEMode {
    struct CollateralConfig {
        uint16 ltv;
        uint16 liquidationThreshold;
        uint16 liquidationBonus;
    }

    function setUserEMode(uint8 categoryId) external;
    function getUserEMode(address user) external view returns (uint256);
    function getEModeCategoryCollateralConfig(uint8 id) external view returns (CollateralConfig memory);
    function getEModeCategoryLabel(uint8 id) external view returns (string memory);
}
