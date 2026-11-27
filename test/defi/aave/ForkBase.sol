// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20, Tokens} from "../../../src/defi/common/DeFiBase.sol";

/// @notice 모든 DeFi 포크 테스트의 공통 기반.
/// @dev 블록을 고정해 결과를 재현 가능하게 한다. 이 블록에서 WETH ≈ $2,140.
///      공개 노드 대부분은 오래된 블록(archive) 조회를 막으므로, archive 를 지원하는
///      drpc 를 기본값으로 쓴다. 자신의 RPC 가 있으면 MAINNET_RPC_URL 로 덮어쓴다.
abstract contract ForkBase is Test {
    uint256 internal constant FORK_BLOCK = 26485695;

    address internal constant WETH = Tokens.WETH;
    address internal constant USDC = Tokens.USDC;

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    /// @dev deal 은 잔고 슬롯을 추측해서 쓰기 때문에 프록시 토큰(USDC)에서 조용히 실패할 수 있다.
    ///      그래서 실제로 들어갔는지 확인한다.
    function _fund(address token, address to, uint256 amount) internal {
        deal(token, to, amount);
        assertEq(IERC20(token).balanceOf(to), amount, "deal failed");
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    /// @dev 사람이 읽는 단위로 표기하기 위한 도우미.
    function _usdc(uint256 whole) internal pure returns (uint256) {
        return whole * 1e6;
    }

    function _weth(uint256 whole) internal pure returns (uint256) {
        return whole * 1e18;
    }
}
