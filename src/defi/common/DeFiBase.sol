// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice 이 예제들이 쓰는 최소한의 ERC20 인터페이스.
interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice WETH(랩드 이더) 인터페이스. deposit 으로 ETH→WETH, withdraw 로 WETH→ETH.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice 이더리움 메인넷 토큰 주소.
/// @dev USDC 주소(0xA0b8...)가 WETH 주소(0xC02a...)보다 작으므로,
///      Uniswap 의 모든 버전에서 USDC 가 token0, WETH 가 token1 이 된다.
library Tokens {
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
}

/// @title DeFiBase
/// @notice 모든 "Actions" 계약의 공통 기반.
///
/// @dev 설계 방식 — 이 계약들은 "소유자가 맡긴 자금으로 프로토콜과 상호작용하는 금고" 이다.
///      - 소유자가 토큰을 계약에 먼저 넣어 둔다.
///      - 계약이 직접 Uniswap / Aave 를 호출하므로 LP 토큰, NFT 포지션, Aave 포지션은
///        모두 이 계약의 주소로 기록된다.
///      - 소유자는 sweep() 으로 언제든 자금을 회수한다.
///
///      토큰 전송은 반드시 반환값을 확인한다(_safeTransfer). 반환값을 무시하면
///      false 를 돌려주는 토큰에서 "돈을 내지 않고 넘어가는" 버그가 생긴다.
abstract contract DeFiBase {
    address public immutable owner;

    error NotOwner();
    error TransferFailed();
    error ApproveFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    /// @notice 계약에 남아 있는 토큰을 소유자가 회수한다.
    function sweep(address token, address to, uint256 amount) external onlyOwner {
        _safeTransfer(token, to, amount);
    }

    /// @dev 반환값까지 확인하는 transfer. 반환값이 없는 토큰(USDT 등)도 허용한다.
    function _safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            token.call(abi.encodeCall(IERC20.transferFrom, (from, to, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.approve, (spender, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert ApproveFailed();
    }

    function _balanceOf(address token) internal view returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }

    /// @dev ETH → WETH. WETH 주소는 메인넷 고정.
    function _wrapETH(uint256 amount) internal {
        IWETH(Tokens.WETH).deposit{value: amount}();
    }

    /// @dev WETH → ETH. 호출 계약은 ETH 를 받기 위해 자체 receive() 를 둬야 한다.
    function _unwrapETH(uint256 amount) internal {
        IWETH(Tokens.WETH).withdraw(amount);
    }
}
