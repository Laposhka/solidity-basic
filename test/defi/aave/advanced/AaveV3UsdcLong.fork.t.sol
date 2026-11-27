// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AaveV3UsdcLong} from "../../../../src/defi/aave/advanced/AaveV3UsdcLong.sol";
import {DeFiBase, IERC20} from "../../../../src/defi/common/DeFiBase.sol";
import {IAaveOracle} from "../../../../src/defi/interfaces/IAave.sol";
import {ISwapRouter, IUniswapV3Pool} from "../../../../src/defi/interfaces/IUniswapV3.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @notice 2단계 ④ USDC 부채 ETH 롱,  ⑤ 자동 리밸런싱
contract AaveV3UsdcLongTest is Test {
    /*//////////////////////////////////////////////////////////////
                    포크 설정과 도우미 (ForkBase 대신 직접 작성)
    //////////////////////////////////////////////////////////////*/

    uint256 internal constant FORK_BLOCK = 26_375_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    IUniswapV3Pool internal constant V3_POOL = IUniswapV3Pool(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    ISwapRouter internal constant ROUTER = ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);

    uint256 internal constant INITIAL = 2 ether;

    /// @dev 개인키가 없는 주소 (vm.addr / makeAddr 주소는 메인넷에 7702 sweeper 가 걸려 있을 수 있다).
    address internal user = _keylessAddress("advanced.long.user");
    address internal keeper = _keylessAddress("advanced.long.keeper");
    address internal whale = _keylessAddress("advanced.long.whale");

    AaveV3UsdcLong internal long;

    function _keylessAddress(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        vm.label(user, "user");
        vm.label(keeper, "keeper");
        vm.label(whale, "whale");

        vm.prank(user);
        long = new AaveV3UsdcLong();
        deal(user, INITIAL);
    }

    function _open(uint256 targetLeverage) internal {
        vm.prank(user);
        long.openLong{value: INITIAL}(targetLeverage, 1e18);
    }

    function _hf() internal view returns (uint256) {
        return long.accountData().healthFactor;
    }

    function _wethPrice() internal view returns (uint256) {
        return IAaveOracle(ORACLE).getAssetPrice(WETH);
    }

    /// @dev Aave 가 읽는 WETH 가격만 바꾼다. 스왑이 없는 검사(HF, 청산가격)에만 쓴다.
    function _mockWethPrice(uint256 price8) internal {
        vm.mockCall(ORACLE, abi.encodeCall(IAaveOracle.getAssetPrice, (WETH)), abi.encode(price8));
    }

    /// @dev ETH 가격을 changeBps 만큼 "실제로" 움직인다.
    ///        ① 고래가 Uniswap V3 0.05% 풀에서 대량 스왑, 가격 한도(sqrtPriceLimitX96)에서 멈춘다
    ///        ② Aave 오라클의 WETH 가격을 새 Uniswap 가격으로 맞춘다
    ///      두 가격을 함께 움직여야 스왑이 낀 리밸런싱·청산의 손익이 현실적으로 나온다.
    ///
    ///      Uniswap 의 raw 가격은 "USDC-wei 1개당 WETH-wei" 라 ETH 의 달러 가격과 반대로 움직인다.
    ///        ETH 가격 × f  →  raw 가격 × 1/f  →  sqrtPrice × 1/√f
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

        newPrice8 = _uniswapUsdcPerWeth() * IAaveOracle(ORACLE).getAssetPrice(USDC) / 1e6;
        _mockWethPrice(newPrice8);
    }

    /// @dev Uniswap 현재가: WETH 1개당 USDC (6자리)
    function _uniswapUsdcPerWeth() internal view returns (uint256) {
        (uint160 sqrtP,,,,,,) = V3_POOL.slot0();
        return FullMath.mulDiv(1e18, 1 << 192, uint256(sqrtP) * uint256(sqrtP));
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
                    도우미 자체 검증
    //////////////////////////////////////////////////////////////*/

    /// @dev 가격 이동 도우미가 의도한 만큼 움직이고, 오라클과 Uniswap 이 일치하는지 확인.
    function test_Helper_MoveEthPriceMovesBothVenues() public {
        uint256 before = _uniswapUsdcPerWeth();
        uint256 newPrice8 = _moveEthPrice(-1_000);

        assertApproxEqRel(_uniswapUsdcPerWeth(), before * 90 / 100, 1e15, "Uniswap -10%");
        assertApproxEqRel(_wethPrice(), _uniswapUsdcPerWeth() * 100, 2e14, "oracle follows Uniswap");
        console.log("ETH price before (USDC 6dp):", before);
        console.log("ETH price after  (USD 8dp) :", newPrice8);
    }

    /*//////////////////////////////////////////////////////////////
                    ④ ETH 롱 열기
    //////////////////////////////////////////////////////////////*/

    /// @dev 2 ETH 로 3배: 담보 약 6 WETH, 부채 약 4 WETH 어치 USDC, HF ≈ 0.84 × 3 / 2 = 1.26
    function test_OpenLong_3x() public {
        _open(3e18);

        assertApproxEqRel(long.leverage(), 3e18, 1e16, "~3x");
        assertApproxEqRel(long.collateralWeth(), 6 ether, 5e15, "~6 WETH (swap costs)");
        assertApproxEqRel(_hf(), 1.26e18, 1e16, "HF ~1.26");
        assertEq(user.balance, 0);

        uint256 liq = long.liquidationPrice();
        console.log("ETH price        (USD 8dp):", _wethPrice());
        console.log("liquidation price(USD 8dp):", liq);
        console.log("drop to liquidation (bps) :", (_wethPrice() - liq) * 10_000 / _wethPrice());
        console.log("leverage (x1e18):", long.leverage());
        console.log("health factor   :", _hf());
    }

    /// @dev 계산한 청산 가격 바로 위에서는 HF > 1, 바로 아래에서는 HF < 1 이어야 한다.
    function test_LiquidationPrice_IsWhereHealthFactorCrossesOne() public {
        _open(3e18);
        uint256 liq = long.liquidationPrice();

        _mockWethPrice(liq * 1001 / 1000);
        assertGt(_hf(), 1e18, "just above -> safe");

        _mockWethPrice(liq * 999 / 1000);
        assertLt(_hf(), 1e18, "just below -> liquidatable");
    }

    /// @dev 1단계와 달리 가격이 순자산을 움직인다. 3배면 ETH +10% → 순자산 약 +30%.
    function test_LeverageEffect_PriceMoveIsAmplified() public {
        _open(3e18);
        uint256 lev = long.leverage();
        uint256 equity0 = long.equityBase();

        _mockWethPrice(_wethPrice() * 110 / 100);
        uint256 gainBps = (long.equityBase() - equity0) * 10_000 / equity0;

        assertApproxEqRel(gainBps, 1_000 * lev / 1e18, 1e16, "+10% x leverage");
        console.log("ETH +10% -> equity (bps):", gainBps);
    }

    /// @dev 슬리피지 허용을 0 으로 두면 Uniswap 수수료(0.05%)만으로도 최소 수령량을 못 맞춘다.
    function test_RevertWhen_SlippageLimitTooTight() public {
        vm.startPrank(user);
        long.setMaxSlippageBps(0);
        vm.expectRevert();
        long.openLong{value: INITIAL}(3e18, 1e18);
        vm.stopPrank();
    }

    function test_RevertWhen_InvalidOpen() public {
        vm.startPrank(user);
        vm.expectRevert(AaveV3UsdcLong.ZeroAmount.selector);
        long.openLong(3e18, 1e18);
        vm.expectRevert(AaveV3UsdcLong.LeverageTooLow.selector);
        long.openLong{value: INITIAL}(1e18, 1e18);
        vm.stopPrank();

        deal(keeper, INITIAL);
        vm.prank(keeper);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        long.openLong{value: INITIAL}(3e18, 1e18);
    }

    /*//////////////////////////////////////////////////////////////
                    ⑤ 리밸런싱
    //////////////////////////////////////////////////////////////*/

    function test_Rebalance_RevertsWhenInBand() public {
        _open(3e18);
        uint256 hf = _hf();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AaveV3UsdcLong.InBand.selector, hf));
        long.rebalance();
    }

    /// @dev ETH -10% → HF ≈ 1.26 × 0.9 = 1.13 < 1.2 → 담보를 팔아 부채를 갚아 1.3 으로.
    function test_Rebalance_DeleversAfterEthDrop() public {
        _open(3e18);
        uint256 debtBefore = long.accountData().totalDebtBase;

        _moveEthPrice(-1_000);
        uint256 hfLow = _hf();
        assertLt(hfLow, long.LOW_HF(), "below the band");

        vm.prank(keeper); // 소유자가 아닌 누구나 호출할 수 있다
        long.rebalance();

        assertApproxEqRel(_hf(), long.TARGET_HF(), 1e16, "back to ~1.3");
        assertLt(long.accountData().totalDebtBase, debtBefore * 90 / 100, "debt reduced");

        console.log("HF after -10%  :", hfLow);
        console.log("HF after rebal :", _hf());
        console.log("leverage after (x1e18):", long.leverage());
    }

    /// @dev ETH +20% → HF ≈ 1.26 × 1.2 = 1.51 > 1.4 → USDC 를 더 빌려 WETH 를 사서 1.3 으로.
    function test_Rebalance_LeversUpAfterEthRise() public {
        _open(3e18);
        uint256 debtBefore = long.accountData().totalDebtBase;

        _moveEthPrice(2_000);
        uint256 hfHigh = _hf();
        assertGt(hfHigh, long.HIGH_HF(), "above the band");

        vm.prank(keeper);
        long.rebalance();

        assertApproxEqRel(_hf(), long.TARGET_HF(), 1e16, "back to ~1.3");
        assertGt(long.accountData().totalDebtBase, debtBefore, "borrowed more");

        console.log("HF after +20%  :", hfHigh);
        console.log("HF after rebal :", _hf());
        console.log("leverage after (x1e18):", long.leverage());
    }

    /// @dev 같은 두 번의 하락(-12%, 다시 -12%)을 리밸런싱 없이 / 중간에 한 번 리밸런싱하고 비교한다.
    ///        리밸런싱 없음: HF 1.26 × 0.88 × 0.88 ≈ 0.98  → 청산 가능
    ///        한 번 리밸런싱: 1.26 × 0.88 ≈ 1.11 → 1.3 으로 복구 → × 0.88 ≈ 1.14  → 안전
    function test_Rebalance_KeepsPositionOutOfLiquidation() public {
        _open(3e18);
        uint256 snap = vm.snapshotState();

        // A: 리밸런싱 없음
        _moveEthPrice(-1_200);
        _moveEthPrice(-1_200);
        uint256 hfWithout = _hf();

        vm.revertToState(snap);

        // B: 첫 하락 뒤 리밸런싱
        _moveEthPrice(-1_200);
        vm.prank(keeper);
        long.rebalance();
        _moveEthPrice(-1_200);
        uint256 hfWith = _hf();

        assertLt(hfWithout, 1e18, "without rebalancing: liquidatable");
        assertGt(hfWith, 1.1e18, "with one rebalance: safe");

        console.log("HF after two drops, no rebalance  :", hfWithout);
        console.log("HF after two drops, one rebalance :", hfWith);
    }
}
