// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DeFiBase, IERC20, IWETH} from "../../common/DeFiBase.sol";
import {IAaveV3Pool, IAaveV3DataProvider, IFlashLoanSimpleReceiver} from "../../interfaces/IAave.sol";

/// @title VulnerableLeverage  (3단계 ⑧ — 공격 대상, 실제로 쓰면 안 됨)
/// @notice 원본 AaveV3Leverage 의 플래시 개설 로직에서 initiator 검사 "한 줄" 만 뺀 버전.
///
/// @dev 무엇이 문제인가
///      Aave 의 flashLoanSimple(receiver, ...) 는 누구나 호출할 수 있고, receiver 를 아무 주소로 지정할 수 있다.
///      그러면 Pool 이 그 receiver 의 executeOperation 을 부른다. msg.sender 는 언제나 Pool 이므로
///        if (msg.sender != address(POOL)) revert NotPool();
///      만으로는 "누가 이 플래시론을 시작했는가" 를 구분할 수 없다. 그것을 알려 주는 것이 initiator 인자다.
///
///      initiator 를 확인하지 않으면 공격자가 이 계약을 receiver 로 지정해 플래시론을 걸 수 있고,
///      콜백은 "받은 WETH 를 담보로 넣고 원금 + 수수료만큼 빌린다" 를 그대로 실행한다.
///      결과: 공격자는 한 푼도 내지 않고, 피해자 포지션의 레버리지를 원하는 만큼 키우고 수수료를 물린다.
///      minHealthFactor 도 공격자가 data 로 넘기므로 0 을 주면 아무 제한이 없다.
contract VulnerableLeverage is DeFiBase, IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);

    uint256 internal constant WAD = 1e18;

    error ZeroAmount();
    error NotPool();
    error NotHealthy();

    function openLeverageWithFlash(uint256 minHealthFactor) external payable {
        if (msg.sender != owner) revert NotOwner();
        if (msg.value == 0) revert ZeroAmount();

        IWETH(WETH).deposit{value: msg.value}();
        POOL.flashLoanSimple(address(this), WETH, msg.value * 2, abi.encode(minHealthFactor), 0);
    }

    function executeOperation(address asset, uint256 amount, uint256 premium, address, /* initiator */ bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        // ⚠ 여기에 있어야 할 검사가 빠져 있다:
        //    if (initiator != address(this)) revert FlashNotActive();

        _safeApprove(WETH, address(POOL), IERC20(WETH).balanceOf(address(this)));
        POOL.supply(WETH, IERC20(WETH).balanceOf(address(this)), address(this), 0);
        POOL.borrow(WETH, amount + premium, 2, 0, address(this));

        (,,,,, uint256 hf) = POOL.getUserAccountData(address(this));
        if (hf < abi.decode(data, (uint256))) revert NotHealthy();

        _safeApprove(asset, address(POOL), amount + premium);
        return true;
    }

    function collateralWeth() public view returns (uint256) {
        (address aWeth,,) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(aWeth).balanceOf(address(this));
    }

    function debtWeth() public view returns (uint256) {
        (,, address variableDebtWeth) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(variableDebtWeth).balanceOf(address(this));
    }

    function leverage() external view returns (uint256) {
        uint256 c = collateralWeth();
        return c * WAD / (c - debtWeth());
    }
}
