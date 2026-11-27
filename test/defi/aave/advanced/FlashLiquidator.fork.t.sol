// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {FlashLiquidator} from "../../../../src/defi/aave/advanced/FlashLiquidator.sol";
import {AaveV3UsdcLong} from "../../../../src/defi/aave/advanced/AaveV3UsdcLong.sol";
import {DeFiBase, IERC20} from "../../../../src/defi/common/DeFiBase.sol";
import {IAaveOracle, IAaveV3DataProvider} from "../../../../src/defi/interfaces/IAave.sol";
import {ISwapRouter, IUniswapV3Pool} from "../../../../src/defi/interfaces/IUniswapV3.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @notice 2단계 ⑥ 플래시 청산 봇.
///         피해자: 2 ETH 로 4.5배 ETH 롱 (HF = 0.84 × 4.5 / 3.5 ≈ 1.08)
///         ETH 가 10% 떨어지면 HF ≈ 0.97 → 청산 가능, HF ≥ 0.95 이므로 부채의 50% 까지.
contract FlashLiquidatorTest is Test {
    /*//////////////////////////////////////////////////////////////
                    포크 설정과 도우미 (ForkBase 대신 직접 작성)
    //////////////////////////////////////////////////////////////*/

    uint256 internal constant FORK_BLOCK = 26_375_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    IAaveV3DataProvider internal constant DATA = IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IUniswapV3Pool internal constant V3_POOL = IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    ISwapRouter internal constant ROUTER = ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);

    address internal victimOwner = _keylessAddress("advanced.liq.victim");
    address internal botOwner = _keylessAddress("advanced.liq.bot");
    address internal stranger = _keylessAddress("advanced.liq.stranger");
    address internal whale = _keylessAddress("advanced.liq.whale");

    AaveV3UsdcLong internal victim;
    FlashLiquidator internal bot;

    function _keylessAddress(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        vm.label(victimOwner, "victimOwner");
        vm.label(botOwner, "botOwner");
        vm.label(whale, "whale");

        // 피해자 포지션: 2 ETH, 4.5배 롱
        vm.prank(victimOwner);
        victim = new AaveV3UsdcLong();
        deal(victimOwner, 2 ether);
        vm.prank(victimOwner);
        victim.openLong{value: 2 ether}(4.5e18, 1e18);

        vm.prank(botOwner);
        bot = new FlashLiquidator();
    }

    function _victimDebt() internal view returns (uint256) {
        (,, address variableDebtUsdc) = DATA.getReserveTokensAddresses(USDC);
        return IERC20(variableDebtUsdc).balanceOf(address(victim));
    }

    function _victimHf() internal view returns (uint256) {
        return victim.accountData().healthFactor;
    }

    /// @dev ETH 가격을 Uniswap 과 Aave 오라클에서 함께 움직인다 (AaveV3UsdcLong 테스트와 같은 방식).
    function _moveEthPrice(int256 changeBps) internal returns (uint256 newPrice8) {
        (uint160 sqrtP,,,,,,) = V3_POOL.slot0();
        uint256 fWad = uint256(int256(10_000) + changeBps) * 1e14;
        uint160 target = uint160(uint256(sqrtP) * 1e18 / _sqrt(fWad * 1e18));

        bool ethDown = changeBps < 0;
        (address tokenIn, address tokenOut, uint256 amountIn) =
            ethDown ? (WETH, USDC, uint256(500_000 ether)) : (USDC, WETH, uint256(2_000_000_000e6));

        deal(tokenIn, whale, amountIn);
        vm.startPrank(whale);
        IERC20(tokenIn).approve(address(ROUTER), amountIn);
        ROUTER.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: 500,
                recipient: whale,
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: target
            })
        );
        vm.stopPrank();

        (uint160 newSqrt,,,,,,) = V3_POOL.slot0();
        uint256 usdcPerWeth6 = FullMath.mulDiv(1e18, 1 << 192, uint256(newSqrt) * uint256(newSqrt));
        newPrice8 = usdcPerWeth6 * IAaveOracle(ORACLE).getAssetPrice(USDC) / 1e6;
        vm.mockCall(ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(newPrice8));
    }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = x / 2 + 1;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }

    /*//////////////////////////////////////////////////////////////
                              테스트
    //////////////////////////////////////////////////////////////*/

    function test_Setup_VictimIsHealthyAt4_5x() public view {
        assertApproxEqRel(victim.leverage(), 4.5e18, 1e16);
        assertGt(_victimHf(), 1e18);
        console.log("victim HF        :", _victimHf());
        console.log("victim liq price :", victim.liquidationPrice());
    }

    /// @dev 자기 자금 0 으로 청산하고 이익을 낸다.
    function test_Liquidate_AfterEthDrop_ProfitsWithZeroCapital() public {
        uint256 debtBefore = _victimDebt();
        _moveEthPrice(-1_000);

        uint256 hf = _victimHf();
        assertLt(hf, 1e18, "liquidatable");
        assertGe(hf, 0.95e18, "50% close factor band");

        assertEq(IERC20(USDC).balanceOf(address(bot)), 0, "bot starts with nothing");
        uint256 cover = debtBefore / 2;

        vm.prank(botOwner);
        uint256 profit = bot.liquidate(address(victim), cover, 0);

        assertGt(profit, 0, "profitable");
        assertEq(IERC20(USDC).balanceOf(botOwner), profit, "profit sent to the owner");
        assertEq(bot.lastDebtRepaid(), cover);
        assertApproxEqRel(_victimDebt(), debtBefore - cover, 1e12, "victim debt halved");
        assertGt(_victimHf(), hf, "victim healthier after");

        console.log("victim HF before  :", hf);
        console.log("victim HF after   :", _victimHf());
        console.log("debt repaid (USDC-wei):", bot.lastDebtRepaid());
        console.log("WETH seized (wei)     :", bot.lastCollateralSeized());
        console.log("flash premium (USDC-wei):", bot.lastFlashPremium());
        console.log("profit      (USDC-wei):", profit);
        console.log("profit / repaid (bps) :", profit * 10_000 / cover);
    }

    /// @dev 기대 이익보다 높은 minProfit 을 걸면 스왑의 최소 수령량을 못 맞춰 전체가 되돌려진다.
    function test_RevertWhen_MinProfitNotMet() public {
        uint256 cover = _victimDebt() / 2;
        _moveEthPrice(-1_000);

        vm.prank(botOwner);
        vm.expectRevert();
        bot.liquidate(address(victim), cover, cover / 10); // 10% 이익 요구 — 보너스는 5% 뿐
    }

    function test_RevertWhen_PositionIsHealthy() public {
        uint256 cover = _victimDebt() / 2;
        vm.prank(botOwner);
        vm.expectRevert();
        bot.liquidate(address(victim), cover, 0);
    }

    function test_RevertWhen_NotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        bot.liquidate(address(victim), 1, 0);
    }
}
