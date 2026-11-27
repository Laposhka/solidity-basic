// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20, Tokens} from "../../src/defi/common/DeFiBase.sol";

/// @notice 모든 DeFi 포크 테스트의 공통 기반.
/// @dev 블록을 고정해 결과를 재현 가능하게 한다. 이 블록에서 WETH ≈ $2,140.
///      공개 노드 대부분은 오래된 블록(archive) 조회를 막으므로, archive 를 지원하는
///      drpc 를 기본값으로 쓴다. 자신의 RPC 가 있으면 MAINNET_RPC_URL 로 덮어쓴다.
abstract contract ForkBase is Test {
    uint256 internal constant FORK_BLOCK = 26485695;

    /*//////////////////////////////////////////////////////////////
          가장 많이 쓰이는 기초 토큰 (모든 프로토콜 테스트가 상속한다)
    //////////////////////////////////////////////////////////////*/

    address internal constant WETH = Tokens.WETH; //                                  18자리
    address internal constant USDC = Tokens.USDC; //                                   6자리, 프록시
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7; //   6자리, transfer/approve 가 bool 을 돌려주지 않는다
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F; //    18자리
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599; //   8자리

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
        _labelMainnet();
    }

    /// @dev trace 에서 주소 대신 이름이 보이도록 한다 (forge test -vvvv).
    ///      프록시는 delegatecall 대상(구현 계약)도 trace 에 나오므로 같이 붙인다.
    ///      구현 주소와 오라클은 업그레이드로 바뀔 수 있다 — FORK_BLOCK 기준 값이다.
    ///      테스트에서 만든 계약이나 계정은 각 테스트에서 vm.label 로 따로 붙인다.
    function _labelMainnet() internal {
        // 토큰
        vm.label(WETH, "WETH");
        vm.label(USDC, "USDC");
        vm.label(USDT, "USDT");
        vm.label(DAI, "DAI");
        vm.label(WBTC, "WBTC");
        vm.label(0x43506849D7C04F9138D1A2050bbF3A0c054402dd, "USDC.impl");

        // Uniswap
        vm.label(0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D, "UniV2Router");
        vm.label(0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc, "UniV2Pair(USDC/WETH)");
        vm.label(0xE592427A0AEce92De3Edee1F18E0157C05861564, "UniV3Router");
        vm.label(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640, "UniV3Pool(USDC/WETH 0.05%)");
        vm.label(0x000000000004444c5dc75cB358380D2e3dE08A90, "UniV4PoolManager");

        // Aave V3
        vm.label(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2, "AaveV3Pool");
        vm.label(0x728a138A4823392C2EFA55e028d434F526fE03CF, "AaveV3Pool.impl");
        vm.label(0x41393e5e337606dc3821075Af65AeE84D7688CBD, "AaveV3DataProvider");
        vm.label(0x54586bE62E3c3580375aE3723C145253060Ca0C2, "AaveV3Oracle");
        vm.label(0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8, "aEthWETH");
        vm.label(0xeA51d7853EEFb32b6ee06b1C12E6dcCA88Be0fFE, "variableDebtEthWETH");
        vm.label(0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c, "aEthUSDC");
        vm.label(0x72E95b8931767C79bA4EeE721354d6E99a61D004, "variableDebtEthUSDC");

        // Aave V2
        vm.label(0x7d2768dE32b0b80b7a3454c06BdAc94A69DDc7A9, "AaveV2Pool");
        vm.label(0x02D84abD89Ee9DB409572f19B6e1596c301F3c81, "AaveV2Pool.impl");
        vm.label(0x057835Ad21a177dbdd3090bB1CAE03EaCF78Fc6d, "AaveV2DataProvider");
        vm.label(0xA50ba011c48153De246E5192C8f9258A2ba79Ca9, "AaveV2Oracle");
        vm.label(0x5300A1a15135EA4dc7aD5a167152C01EFc9b192A, "AaveV2PoolAdmin");
        vm.label(0x030bA81f1c18d280636F32af80b9AAd02Cf0854e, "aWETH(V2)");
        vm.label(0x4e977830ba4bd783C0BB7F15d3e243f73FF57121, "stableDebtWETH(V2)");
        vm.label(0xF63B34710400CAd3e044cFfDcAb00a0f32E33eCf, "variableDebtWETH(V2)");
        vm.label(0xBcca60bB61934080951369a648Fb03DF4F96263C, "aUSDC(V2)");
        vm.label(0xE4922afAB0BbaDd8ab2a88E0C79d884Ad337fcA6, "stableDebtUSDC(V2)");
        vm.label(0x619beb58998eD2278e08620f97007e1116D5D25b, "variableDebtUSDC(V2)");

        // Compound V2
        vm.label(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B, "Comptroller");
        vm.label(0xBafE01ff935C7305907c33BF824352eE5979B526, "Comptroller.impl");
        vm.label(0x8CF42B08AD13761345531b839487aA4d113955d9, "CompoundOracle");
        vm.label(0x6d903f6003cca6255D85CcA4D3B5E5146dC33925, "CompoundTimelock");
        vm.label(0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5, "cETH");
        vm.label(0x39AA39c021dfbaE8faC545936693aC917d5E7563, "cUSDC");
        vm.label(0xF9583618169920c544Ec89795a346F487cB5a227, "cETH.rateModel");
        vm.label(0xD8EC56013EA119E7181d231E5048f90fBbe753c0, "cUSDC.rateModel");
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
