// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title 공유 플래시론 콜백 타입
/// @notice 이 레포의 레버리지·청산 예제들이 flashloan 콜백(executeOperation / uniswapV2Call)에
///         실어 보내는 데이터를 하나로 통일한 것이다. 예전에는 계약마다
///         `enum Action{OPEN,CLOSE}` + `struct FlashCallbackData{Action;minHealthFactor}` 를
///         따로 복사해 두었는데, 의미가 같아 공유 타입으로 합쳤다.
///
/// @dev 각 action 이 쓰는 필드:
///      - OPEN  : primary = 목표 최소 헬스팩터(minHealthFactor) 또는 소유자 투입금(ownFunds)
///      - CLOSE : primary = 목표 최소 헬스팩터(디레버리지/인출도 CLOSE 로 매핑)
///      - LIQUIDATE : primary = 최소 이윤(minProfit), target = 청산 대상(user/borrower)
enum FlashAction {
    OPEN,
    CLOSE,
    LIQUIDATE
}

struct FlashCallbackData {
    FlashAction action;
    uint256 primary;
    address target;
}
