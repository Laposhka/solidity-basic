// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AaveV3LeverageAdvanced} from "./AaveV3LeverageAdvanced.sol";
import {IAaveV3PoolEMode} from "./IAaveEMode.sol";

/// @title AaveV3EModeLeverage  (3단계 ⑩)
/// @notice 1단계 계약에 eMode 를 더한다. 나머지 기능(정확히 N배, 닫기, carry)은 그대로 물려받는다.
///
///         eMode 1 "ETH correlated" (포크 블록 기준)
///                       일반 모드   eMode
///           LTV          81%       93%
///           청산기준      84%       95%
///           청산 보너스    5%        1%
///           최대 배수     5.26배    14.3배
///
/// @dev 서로 가격이 거의 같이 움직이는 자산끼리만 묶어 더 높은 LTV 를 허용하는 것이 eMode 다.
///      대신 청산 보너스가 1% 로 낮다 — 가격 위험이 작으니 청산자에게 줄 할인도 작다.
///      주의: WETH/WETH 는 가격 위험이 없어도, 대출금리 > 예치금리면 레버리지가 클수록 손실이 커지고
///      HF 가 1 에 가까워 이자만으로도 청산 위험이 생긴다.
contract AaveV3EModeLeverage is AaveV3LeverageAdvanced {
    uint8 public constant ETH_CORRELATED = 1;

    error EModeAlreadyEnabled();

    /// @notice eMode 카테고리를 켠다. 포지션을 열기 전에 호출한다.
    function enableEMode(uint8 categoryId) external {
        if (msg.sender != owner) revert NotOwner();
        IAaveV3PoolEMode(address(POOL)).setUserEMode(categoryId);
    }

    function eModeCategory() public view returns (uint256) {
        return IAaveV3PoolEMode(address(POOL)).getUserEMode(address(this));
    }

    /// @notice eMode 가 켜져 있으면 eMode 의 LTV 로 최대 배수를 계산한다.
    function maxLeverage() public view override returns (uint256) {
        uint256 category = eModeCategory();
        if (category == 0) return super.maxLeverage();

        uint256 ltv = IAaveV3PoolEMode(address(POOL)).getEModeCategoryCollateralConfig(uint8(category)).ltv;
        return WAD * BPS / (BPS - ltv);
    }
}
