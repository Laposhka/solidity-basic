// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AaveV3Actions} from "../../../src/defi/aave/AaveV3Actions.sol";
import {AaveV3UsdcLong} from "../../../src/defi/aave/advanced/AaveV3UsdcLong.sol";
import {DeFiBase, IERC20} from "../../../src/defi/common/DeFiBase.sol";
import {IAaveOracle, IAaveV3DataProvider} from "../../../src/defi/interfaces/IAave.sol";
import {ISwapRouter, IUniswapV3Pool} from "../../../src/defi/interfaces/IUniswapV3.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @notice AaveV3Actions.flashLiquidate — Actions 계약에 새로 넣은 "자기자금 0 플래시 청산".
///         advanced/FlashLiquidator 와 같은 흐름을 Actions 의 flashLoanSimple 콜백 위에서 수행한다.
///         피해자: 2 ETH 로 4.5배 ETH 롱. ETH 10% 하락 → HF<1, HF≥0.95 이므로 부채의 50% 까지 청산.
contract AaveV3ActionsFlashLiquidateTest is Test {
    uint256 internal constant FORK_BLOCK = 26_375_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    uint24 internal constant FEE = 500;
    IAaveV3DataProvider internal constant DATA =
        IAaveV3DataProvider(0x41393e5e337606dc3821075Af65AeE84D7688CBD);
    IUniswapV3Pool internal constant V3_POOL =
        IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    ISwapRouter internal constant ROUTER = ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);

    address internal victimOwner = _keylessAddress("actions.liq.victim");
    address internal botOwner = _keylessAddress("actions.liq.bot");
    address internal stranger = _keylessAddress("actions.liq.stranger");
    address internal whale = _keylessAddress("actions.liq.whale");

    AaveV3UsdcLong internal victim;
    AaveV3Actions internal bot;

    function _keylessAddress(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);

        vm.prank(victimOwner);
        victim = new AaveV3UsdcLong();
        deal(victimOwner, 2 ether);
        vm.prank(victimOwner);
        victim.openLong{value: 2 ether}(4.5e18, 1e18);

        vm.prank(botOwner);
        bot = new AaveV3Actions();
    }

    function _victimDebt() internal view returns (uint256) {
        (,, address variableDebtUsdc) = DATA.getReserveTokensAddresses(USDC);
        return IERC20(variableDebtUsdc).balanceOf(address(victim));
    }

    function _victimHf() internal view returns (uint256) {
        return victim.accountData().healthFactor;
    }

    /// @dev ETH 가격을 Uniswap 과 Aave 오라클에서 함께 움직인다.
    function _moveEthPrice(int256 changeBps) internal {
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
                fee: FEE,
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
        uint256 newPrice8 = usdcPerWeth6 * IAaveOracle(ORACLE).getAssetPrice(USDC) / 1e6;
        vm.mockCall(
            ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(newPrice8)
        );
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

    /// @dev 자기 자금 0 으로 flashLiquidate → 이익은 owner 에게.
    function test_FlashLiquidate_ProfitsWithZeroCapital() public {
        uint256 debtBefore = _victimDebt();
        _moveEthPrice(-1_000);

        uint256 hf = _victimHf();
        assertLt(hf, 1e18, "liquidatable");
        assertGe(hf, 0.95e18, "50% close factor band");

        assertEq(IERC20(USDC).balanceOf(address(bot)), 0, "bot starts with nothing");
        uint256 cover = debtBefore / 2;

        vm.prank(botOwner);
        uint256 profit = bot.flashLiquidate(WETH, USDC, address(victim), cover, FEE, 0);

        assertGt(profit, 0, "profitable");
        assertEq(IERC20(USDC).balanceOf(botOwner), profit, "profit sent to owner");
        assertEq(bot.lastDebtRepaid(), cover, "repaid exactly the cover");
        assertApproxEqRel(_victimDebt(), debtBefore - cover, 1e12, "victim debt halved");
        assertGt(_victimHf(), hf, "victim healthier after");
        assertEq(IERC20(USDC).balanceOf(address(bot)), 0, "no debt-asset dust left in bot");

        console.log("victim HF before :", hf);
        console.log("victim HF after  :", _victimHf());
        console.log("debt repaid      :", bot.lastDebtRepaid());
        console.log("WETH seized      :", bot.lastCollateralSeized());
        console.log("profit (USDC-wei):", profit);
    }

    /// @dev 기대 이익보다 높은 minProfit 을 걸면 스왑 최소 수령량을 못 맞춰 전체가 되돌려진다.
    function test_RevertWhen_MinProfitNotMet() public {
        uint256 cover = _victimDebt() / 2;
        _moveEthPrice(-1_000);

        vm.prank(botOwner);
        vm.expectRevert();
        bot.flashLiquidate(WETH, USDC, address(victim), cover, FEE, cover / 10); // 10% 요구 — 보너스는 5% 뿐
    }

    function test_RevertWhen_PositionIsHealthy() public {
        uint256 cover = _victimDebt() / 2;
        vm.prank(botOwner);
        vm.expectRevert();
        bot.flashLiquidate(WETH, USDC, address(victim), cover, FEE, 0);
    }

    function test_RevertWhen_NotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        bot.flashLiquidate(WETH, USDC, address(victim), 1, FEE, 0);
    }
}
