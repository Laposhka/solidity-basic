// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {CompV2Leverage} from "../../../src/defi/compound/CompV2Leverage.sol";
import {DeFiBase, IERC20, Tokens} from "../../../src/defi/common/DeFiBase.sol";
import {ICToken, IComptroller, ICompoundOracle} from "../../../src/defi/interfaces/ICompoundV2.sol";

/// @notice 모든 DeFi 포크 테스트의 공통 기반.
/// @dev 블록을 고정해 결과를 재현 가능하게 한다. 이 블록에서 ETH ≈ $1,690 (Compound 오라클).
///      공개 노드 대부분은 오래된 블록(archive) 조회를 막으므로, archive 를 지원하는
///      drpc 를 기본값으로 쓴다. 자신의 RPC 가 있으면 MAINNET_RPC_URL 로 덮어쓴다.
abstract contract ForkBase is Test {
    uint256 internal constant FORK_BLOCK = 26485695;

    address internal constant WETH = Tokens.WETH;
    address internal constant USDC = Tokens.USDC;

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }
}

/// @notice 3 ETH 로 Compound V2 "ETH 4배 롱" (담보 cETH, 부채 DAI) 을 열고 닫는다.
///         목표: 담보 12 ETH, 부채 9 ETH 어치 DAI, HF = 12 × 0.825 / 9 ≈ 1.10
contract CompV2LeverageTest is ForkBase {
    IComptroller internal constant COMPTROLLER =
        IComptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    address internal constant CETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address internal constant CDAI = 0x5d3a536E4D6DbD6114cc1Ead35777bAB948E3643;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address internal constant TIMELOCK = 0x6d903f6003cca6255D85CcA4D3B5E5146dC33925;

    uint256 internal constant INITIAL = 3 ether;
    uint256 internal constant CF = 0.825e18;

    CompV2Leverage internal leverager;
    /// @dev closeLeverage 가 ETH 를 보내므로 개인키가 없는 주소를 쓴다 (EIP-7702 sweeper 방지).
    address internal user = address(uint160(uint256(keccak256("solidity-learn.compound-v2.user"))));
    address internal attacker =
        address(uint160(uint256(keccak256("solidity-learn.compound-v2.attacker"))));
    address internal oracle;

    bool internal cEthMintWasPaused;
    bool internal cDaiBorrowWasPaused;

    function setUp() public {
        _fork();
        oracle = COMPTROLLER.oracle();
        assertEq(user.code.length, 0, "user must be a plain account on mainnet");

        // 메인넷 V2 는 폐지 단계. 실제 상태를 기록해 두고 거버넌스 권한으로 cETH 예치와 cDAI 대출을 푼다.
        cEthMintWasPaused = COMPTROLLER.mintGuardianPaused(CETH);
        cDaiBorrowWasPaused = COMPTROLLER.borrowGuardianPaused(CDAI);
        vm.startPrank(TIMELOCK);
        COMPTROLLER._setMintPaused(CETH, false);
        COMPTROLLER._setBorrowPaused(CDAI, false);
        vm.stopPrank();

        vm.label(user, "user");
        vm.label(attacker, "attacker");
        vm.label(CETH, "cETH");
        vm.label(CDAI, "cDAI");

        vm.prank(user);
        leverager = new CompV2Leverage();
        vm.label(address(leverager), "CompV2Leverage");
        deal(user, INITIAL);
    }

    /*//////////////////////////////////////////////////////////////
                              도우미
    //////////////////////////////////////////////////////////////*/

    function _open() internal {
        vm.prank(user);
        leverager.openLeverage{value: INITIAL}(0);
    }

    function _close() internal returns (uint256 ethBack) {
        vm.prank(user);
        ethBack = leverager.closeLeverage();
    }

    function _ethPrice() internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(CETH);
    }

    function _daiPrice() internal view returns (uint256) {
        return ICompoundOracle(oracle).getUnderlyingPrice(CDAI);
    }

    function _mockEthPrice(uint256 price) internal {
        vm.mockCall(
            oracle, abi.encodeCall(ICompoundOracle.getUnderlyingPrice, (CETH)), abi.encode(price)
        );
    }

    /// @dev Aave percentMul 과 같은 반올림(half-up)으로 플래시론 수수료를 계산한다.
    function _premium(uint256 amount) internal view returns (uint256) {
        return (amount * leverager.POOL().FLASHLOAN_PREMIUM_TOTAL() + 5_000) / 10_000;
    }

    /// @dev 레버리지 = 담보가치 / (담보가치 - 부채가치)
    function _leverage() internal view returns (uint256) {
        CompV2Leverage.AccountData memory d = leverager.accountData();
        return d.collateralValue * 1e18 / (d.collateralValue - d.debtValue);
    }

    /// @dev 지금 닫으면 돌려받을 ETH (비용 제외) = 순자산 / ETH 가격
    function _equityEth() internal view returns (uint256) {
        CompV2Leverage.AccountData memory d = leverager.accountData();
        return (d.collateralValue - d.debtValue) * 1e18 / _ethPrice();
    }

    function _assertFullyClosed() internal view {
        (uint256 cEth, uint256 ethSupply, uint256 debtDai, uint256 liquidity, uint256 shortfall) =
            leverager.position();
        assertEq(cEth, 0, "no cETH left");
        assertEq(ethSupply, 0, "no collateral left");
        assertEq(debtDai, 0, "no debt left");
        assertEq(liquidity, 0, "no liquidity");
        assertEq(shortfall, 0, "no shortfall");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH stuck");
        assertEq(_bal(DAI, address(leverager)), 0, "no DAI stuck");
        assertEq(address(leverager).balance, 0, "no ETH stuck");
        assertEq(_bal(DAI, user), 0, "owner got ETH, not DAI");
    }

    function _log() internal view {
        (uint256 cEth, uint256 ethSupply, uint256 debtDai, uint256 liquidity, uint256 shortfall) =
            leverager.position();
        console.log("cEth            :", cEth);
        console.log("ethSupply  (wei):", ethSupply);
        console.log("debtDai    (wei):", debtDai);
        console.log("liquidity  (USD 18dp):", liquidity);
        console.log("shortfall  (USD 18dp):", shortfall);
        console.log("healthFactor    :", leverager.accountData().healthFactor);
        console.log("leverage (x1e18):", _leverage());
    }

    /*//////////////////////////////////////////////////////////////
                            0. 메인넷 상태
    //////////////////////////////////////////////////////////////*/

    function test_Setup_MarketsWerePausedOnMainnet() public view {
        assertTrue(cEthMintWasPaused, "cETH mint paused on mainnet");
        assertTrue(cDaiBorrowWasPaused, "cDAI borrow paused on mainnet");
    }

    /*//////////////////////////////////////////////////////////////
                              1. 열기
    //////////////////////////////////////////////////////////////*/

    /// @dev 담보 ≈ 12 ETH. 스왑 비용(DAI → USDC → WETH, 약 0.2%)만큼 조금 적다.
    ///      기존 코드(DAI/WETH 0.05% 직통 풀)는 11.75 ETH 로 2% 모자라 이 테스트에서 실패한다.
    ///      부채 = 플래시론 원금 + 수수료 (정확히)
    function test_openLeverage() public {
        uint256 flashDai = INITIAL * 3 * _ethPrice() / _daiPrice();

        _open();

        (uint256 cEth, uint256 ethSupply, uint256 debtDai, uint256 liquidity, uint256 shortfall) =
            leverager.position();

        assertGt(cEth, 0, "cETH minted");
        assertApproxEqRel(ethSupply, INITIAL * 4, 5e15, "collateral ~ 12 ETH (within 0.5%)");
        assertLt(ethSupply, INITIAL * 4, "swap cost makes it a bit less");
        assertApproxEqAbs(debtDai, flashDai + _premium(flashDai), 1, "debt = flash DAI + premium");
        assertGt(liquidity, 0, "liquidity > 0");
        assertEq(shortfall, 0, "no shortfall");

        assertApproxEqRel(_leverage(), 4e18, 2e16, "~4x");
        assertApproxEqRel(leverager.accountData().healthFactor, 1.1e18, 1e16, "HF ~ 12 x 0.825 / 9");

        // 자기자금은 전부 포지션으로 들어갔고, 계약에 남은 것은 없다.
        assertEq(user.balance, 0, "user spent 3 ETH");
        assertEq(_bal(WETH, address(leverager)), 0, "no WETH left over");
        assertEq(_bal(DAI, address(leverager)), 0, "no DAI left over");
        assertEq(address(leverager).balance, 0, "no ETH left over");

        _log();
    }

    /// @dev 풀 가격이 오라클보다 5% 나쁘면(얕은 풀, 샌드위치, 조작) 최소 수령액에 걸려 되돌린다.
    ///      오라클의 ETH 가격을 5% 낮춰 "오라클 기준 기대 수령액" 이 실제 시장보다 5% 많게 만든다.
    function test_RevertWhen_SwapIsWorseThanOracle() public {
        _mockEthPrice(_ethPrice() * 95 / 100);

        vm.prank(user);
        vm.expectRevert(bytes("Too little received"));
        leverager.openLeverage{value: INITIAL}(0);
    }

    function test_RevertWhen_MinLiquidityNotMet() public {
        vm.prank(user);
        vm.expectRevert(CompV2Leverage.NotHealthy.selector);
        leverager.openLeverage{value: INITIAL}(type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                        2. 건강도와 ETH 가격
    //////////////////////////////////////////////////////////////*/

    /// @dev 부채가 DAI 라 ETH 가격이 내리면 HF 가 같은 비율로 내린다.
    ///      4배는 HF ≈ 1.10 이라 ETH 가 약 9% 내리면 청산 대상이 된다.
    function test_HealthFactor_DropsWithEthPrice() public {
        _open();
        uint256 price = _ethPrice();
        uint256 hf = leverager.accountData().healthFactor;

        _mockEthPrice(price * 95 / 100);
        assertApproxEqRel(
            leverager.accountData().healthFactor, hf * 95 / 100, 1e12, "ETH -5% -> HF -5%"
        );
        assertEq(leverager.accountData().shortfall, 0, "still safe at -5%");

        uint256 liquidationPrice = price * 1e18 / hf;
        _mockEthPrice(liquidationPrice * 99 / 100);
        assertGt(leverager.accountData().shortfall, 0, "liquidatable just below liquidation price");

        console.log("ETH price         (USD 18dp):", price);
        console.log("liquidation price (USD 18dp):", liquidationPrice);
        console.log("drop to liquidation (bps)   :", (price - liquidationPrice) * 10_000 / price);
    }

    /*//////////////////////////////////////////////////////////////
                              3. 닫기
    //////////////////////////////////////////////////////////////*/

    /// @dev 돌려받는 ETH = 순자산 - (열기·닫기 스왑 비용, 플래시론 수수료 2번)
    ///      9 ETH 어치를 두 번 스왑(각 약 0.2%) + 수수료 0.05% × 2 → 3 ETH 의 약 1.5%.
    ///      기존 코드는 2.74 ETH (-8.6%) 로 이 테스트에서 실패한다.
    function test_closeLeverage() public {
        _open();
        uint256 equity = _equityEth();

        uint256 ethBack = _close();

        assertEq(user.balance, ethBack, "ETH delivered to the owner");
        assertApproxEqRel(ethBack, equity, 1e16, "ETH back ~ equity (within 1%)");
        assertApproxEqRel(ethBack, INITIAL, 2e16, "ETH back ~ 3 ETH (within 2%)");
        _assertFullyClosed();

        console.log("equity   (wei):", equity);
        console.log("ETH back (wei):", ethBack);
        console.log("round-trip cost (bps):", (INITIAL - ethBack) * 10_000 / INITIAL);
    }

    /// @dev 30일 뒤에도 깨끗하게 닫혀야 한다. Compound 이자는 블록 단위라 vm.roll 로 블록을 넘긴다.
    function test_Close_AfterThirtyDays() public {
        _open();
        uint256 debtBefore = leverager.debtDai();

        vm.roll(block.number + 30 * 7_200);
        vm.warp(block.timestamp + 30 days);
        ICToken(CDAI).accrueInterest();
        assertGt(leverager.debtDai(), debtBefore, "borrow interest accrued");

        uint256 ethBack = _close();
        assertEq(user.balance, ethBack);
        _assertFullyClosed();
    }

    /// @dev 청산 대상(HF < 1)이 되어도 플래시론은 "먼저 갚고 나중에 꺼내므로" 스스로 닫을 수 있다.
    function test_Close_WorksEvenWhenLiquidatable() public {
        _open();
        uint256 hf = leverager.accountData().healthFactor;
        _mockEthPrice(_ethPrice() * 0.98e18 / hf); // HF ≈ 0.98
        assertGt(leverager.accountData().shortfall, 0, "liquidatable");

        uint256 ethBack = _close();
        assertGt(ethBack, 0, "still returns ETH");
        _assertFullyClosed();
    }

    function test_Close_WithNoPosition_ReturnsNothing() public {
        assertEq(_close(), 0);
        _assertFullyClosed();
    }

    /*//////////////////////////////////////////////////////////////
                            4. 입력 검증
    //////////////////////////////////////////////////////////////*/

    function test_RevertWhen_NotOwner() public {
        deal(attacker, INITIAL);
        vm.startPrank(attacker);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.openLeverage{value: INITIAL}(0);
        vm.expectRevert(DeFiBase.NotOwner.selector);
        leverager.closeLeverage();
        vm.stopPrank();
    }

    function test_RevertWhen_NoEthSent() public {
        vm.prank(user);
        vm.expectRevert(CompV2Leverage.ZeroAmount.selector);
        leverager.openLeverage(0);
    }

    function test_RevertWhen_ExecuteOperationCalledDirectly() public {
        vm.prank(attacker);
        vm.expectRevert(CompV2Leverage.NotPool.selector);
        leverager.executeOperation(DAI, 1e18, 0, address(leverager), "");
    }

    function test_RevertWhen_FlashInitiatedByOthers() public {
        vm.prank(address(leverager.POOL()));
        vm.expectRevert(CompV2Leverage.FlashNotActive.selector);
        leverager.executeOperation(DAI, 1e18, 0, attacker, "");
    }

    function test_RevertWhen_FlashAssetIsNotDai() public {
        vm.prank(address(leverager.POOL()));
        vm.expectRevert(CompV2Leverage.WrongAsset.selector);
        leverager.executeOperation(USDC, 1e6, 0, address(leverager), "");
    }

    /// @dev receive 는 WETH 와 cETH 가 보낸 ETH 만 받는다.
    function test_RevertWhen_EthSentDirectly() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(leverager).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH transfer rejected");
    }
}
