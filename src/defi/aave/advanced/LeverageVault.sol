// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, IWETH} from "../../common/DeFiBase.sol";
import {IAaveV3Pool, IAaveV3DataProvider, IFlashLoanSimpleReceiver} from "../../interfaces/IAave.sol";

/// @title LeverageVault  (3단계 ⑨)
/// @notice 여러 사용자의 ETH 를 모아 하나의 WETH 3배 포지션으로 운용하는 볼트.
///
///         deposit  : 넣은 ETH 를 3배로 만들어 포지션에 합치고, 늘어난 순자산만큼 지분(share)을 준다.
///         withdraw : 지분 비율만큼 담보와 부채를 함께 줄이고, 남는 순자산을 ETH 로 돌려준다.
///
/// @dev 공정성 원칙 — "각자 자기 비용은 자기가 낸다"
///      - 입금자는 자기 몫 플래시론 수수료를 낸다: 지분은 수수료를 뺀 "실제로 늘어난 순자산" 기준.
///      - 출금자도 자기 몫 수수료를 낸다: 돌려받는 금액에서 빠진다.
///      - 반올림은 항상 볼트(남는 사람들)에게 유리한 쪽으로: 가져갈 담보는 내림, 떠안을 부채는 올림.
///
///      지분 가격 조작(donation) 방어 — OpenZeppelin ERC-4626 과 같은 "가상 지분" 방식.
///        지분 = 늘어난 순자산 × (총지분 + 1e6) / (기존 순자산 + 1)
///      누군가 Aave 에 onBehalfOf=볼트로 직접 예치해 순자산을 부풀려도, 뒤에 들어온 사람의 지분이
///      반올림으로 0 이 되거나 크게 깎이지 않는다.
///
///      소유자가 없다. 관리자 함수도, 토큰을 꺼내는 함수도 없다.
contract LeverageVault is IFlashLoanSimpleReceiver {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    IAaveV3Pool public constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
    IAaveV3DataProvider public constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);

    uint256 public constant TARGET_LEVERAGE = 3e18;
    uint256 public constant MIN_DEPOSIT = 0.01 ether;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    mapping(address => uint256) public sharesOf;
    uint256 public totalShares;

    enum Action {
        DEPOSIT,
        WITHDRAW
    }

    error DepositTooSmall();
    error InvalidShares();
    error NotPool();
    error FlashNotActive();
    error NotWeth();
    error ApproveFailed();
    error EthTransferFailed();

    event Deposited(address indexed user, uint256 ethIn, uint256 equityAdded, uint256 shares);
    event Withdrawn(address indexed user, uint256 shares, uint256 ethOut);

    receive() external payable {
        if (msg.sender != WETH) revert NotWeth();
    }

    /*//////////////////////////////////////////////////////////////
                              입금
    //////////////////////////////////////////////////////////////*/

    function deposit() external payable returns (uint256 shares) {
        if (msg.value < MIN_DEPOSIT) revert DepositTooSmall();

        uint256 equityBefore = totalEquity();

        IWETH(WETH).deposit{value: msg.value}();
        _flash(flashAmountFor(msg.value), abi.encode(Action.DEPOSIT, uint256(0), false));

        // 지분은 "실제로 늘어난 순자산" 기준. 플래시론 수수료는 입금자가 낸 셈이 된다.
        uint256 added = totalEquity() - equityBefore;
        shares = added * (totalShares + VIRTUAL_SHARES) / (equityBefore + VIRTUAL_ASSETS);

        sharesOf[msg.sender] += shares;
        totalShares += shares;
        emit Deposited(msg.sender, msg.value, added, shares);
    }

    /// @notice 자기자금 equity 를 정확히 TARGET_LEVERAGE 배로 만드는 플래시론 금액.
    /// @dev F = E·(N - 1) / (1 + N·p)  (1단계 ② 와 같은 공식)
    function flashAmountFor(uint256 equity) public view returns (uint256) {
        uint256 premiumBps = POOL.FLASHLOAN_PREMIUM_TOTAL();
        return equity * (TARGET_LEVERAGE - WAD) * BPS / (BPS * WAD + TARGET_LEVERAGE * premiumBps);
    }

    /*//////////////////////////////////////////////////////////////
                              출금
    //////////////////////////////////////////////////////////////*/

    /// @notice 지분 shares 만큼 포지션을 줄이고 ETH 를 돌려받는다.
    function withdraw(uint256 shares) external returns (uint256 ethOut) {
        if (shares == 0 || shares > sharesOf[msg.sender]) revert InvalidShares();

        bool isLast = shares == totalShares;
        uint256 debtPart = isLast ? debtWeth() : _mulDivUp(debtWeth(), shares, totalShares); // 올림
        uint256 collPart = isLast ? collateralWeth() : collateralWeth() * shares / totalShares; // 내림

        // 상태를 먼저 바꾼 뒤(Checks-Effects-Interactions) 외부 호출을 한다.
        sharesOf[msg.sender] -= shares;
        totalShares -= shares;

        if (debtPart > 0) {
            _flash(debtPart, abi.encode(Action.WITHDRAW, collPart, isLast));
        } else if (collPart > 0) {
            POOL.withdraw(WETH, collPart, address(this));
        }

        ethOut = IERC20(WETH).balanceOf(address(this));
        IWETH(WETH).withdraw(ethOut);
        (bool ok,) = msg.sender.call{value: ethOut}("");
        if (!ok) revert EthTransferFailed();

        emit Withdrawn(msg.sender, shares, ethOut);
    }

    /*//////////////////////////////////////////////////////////////
                              플래시론 콜백
    //////////////////////////////////////////////////////////////*/

    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert FlashNotActive();

        (Action action, uint256 collPart, bool isLast) = abi.decode(data, (Action, uint256, bool));
        uint256 owed = amount + premium;

        if (action == Action.DEPOSIT) {
            uint256 bal = IERC20(WETH).balanceOf(address(this));
            _approve(WETH, address(POOL), bal);
            POOL.supply(WETH, bal, address(this), 0);
            POOL.borrow(WETH, owed, 2, 0, address(this));
        } else {
            _approve(WETH, address(POOL), amount);
            POOL.repay(WETH, isLast ? type(uint256).max : amount, 2, address(this));
            POOL.withdraw(WETH, isLast ? type(uint256).max : collPart, address(this));
        }

        _approve(asset, address(POOL), owed);
        return true;
    }

    /*//////////////////////////////////////////////////////////////
                              조회
    //////////////////////////////////////////////////////////////*/

    function collateralWeth() public view returns (uint256) {
        (address aWeth,,) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(aWeth).balanceOf(address(this));
    }

    function debtWeth() public view returns (uint256) {
        (,, address variableDebtWeth) = DATA.getReserveTokensAddresses(WETH);
        return IERC20(variableDebtWeth).balanceOf(address(this));
    }

    function totalEquity() public view returns (uint256) {
        return collateralWeth() - debtWeth();
    }

    /// @notice user 지분의 현재 순자산 가치 (WETH, 출금 수수료 제외 전).
    function equityOf(address user) external view returns (uint256) {
        if (totalShares == 0) return 0;
        return totalEquity() * sharesOf[user] / totalShares;
    }

    function leverage() external view returns (uint256) {
        uint256 c = collateralWeth();
        return c * WAD / (c - debtWeth());
    }

    /*//////////////////////////////////////////////////////////////
                              내부 함수
    //////////////////////////////////////////////////////////////*/

    function _flash(uint256 amount, bytes memory data) internal {
        POOL.flashLoanSimple(address(this), WETH, amount, data, 0);
    }

    function _approve(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert ApproveFailed();
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        return (a * b + d - 1) / d;
    }
}
