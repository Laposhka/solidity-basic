// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {LeverageVault} from "../../../../src/defi/aave/advanced/LeverageVault.sol";
import {IERC20} from "../../../../src/defi/common/DeFiBase.sol";
import {IAaveV3Pool} from "../../../../src/defi/interfaces/IAave.sol";

/// @notice 3단계 ⑨ 다중 사용자 레버리지 볼트: 비례성, 공정성, 지분 가격 조작 방어.
contract LeverageVaultTest is Test {
    uint256 internal constant FORK_BLOCK = 26_375_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    IAaveV3Pool internal constant POOL = IAaveV3Pool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);

    address internal alice = _keylessAddress("advanced.vault.alice");
    address internal bob = _keylessAddress("advanced.vault.bob");
    address internal attacker = _keylessAddress("advanced.vault.attacker");

    LeverageVault internal vault;

    function _keylessAddress(string memory label) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(label)))));
    }

    function _fork() internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("https://eth.drpc.org")), FORK_BLOCK);
    }

    function setUp() public {
        _fork();
        vm.label(alice, "alice");
        vm.label(bob, "bob");
        vm.label(attacker, "attacker");
        vault = new LeverageVault();
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        deal(who, amount);
        vm.prank(who);
        shares = vault.deposit{value: amount}();
    }

    function _withdrawAll(address who) internal returns (uint256 ethOut) {
        uint256 shares = vault.sharesOf(who);
        vm.prank(who);
        ethOut = vault.withdraw(shares);
    }

    function _premium(uint256 amount) internal view returns (uint256) {
        return (amount * POOL.FLASHLOAN_PREMIUM_TOTAL() + 5_000) / 10_000;
    }

    /*//////////////////////////////////////////////////////////////
                              기본 동작
    //////////////////////////////////////////////////////////////*/

    /// @dev 첫 입금 뒤 포지션은 정확히 3배, 입금자의 순자산 = 입금액 - 플래시 수수료.
    function test_Deposit_PositionIs3xAndEquityIsNetOfPremium() public {
        _deposit(alice, 2 ether);

        uint256 flashAmount = vault.flashAmountFor(2 ether);
        assertApproxEqRel(vault.leverage(), 3e18, 1e9, "exactly 3x");
        assertApproxEqAbs(vault.equityOf(alice), 2 ether - _premium(flashAmount), 10, "deposit minus own premium");

        console.log("alice shares     :", vault.sharesOf(alice));
        console.log("alice equity(wei):", vault.equityOf(alice));
    }

    /// @dev 넣고 바로 빼면 수수료 두 번(입금 때 · 출금 때)만큼 줄어서 돌아온다.
    function test_Withdraw_FullReturnsDepositMinusTwoPremiums() public {
        _deposit(alice, 2 ether);
        uint256 debt = vault.debtWeth();
        uint256 depositFee = _premium(vault.flashAmountFor(2 ether));

        uint256 back = _withdrawAll(alice);

        assertApproxEqAbs(back, 2 ether - depositFee - _premium(debt), 20);
        assertEq(alice.balance, back);
        assertEq(vault.totalShares(), 0);
        assertEq(vault.collateralWeth(), 0, "vault fully unwound");
        assertEq(vault.debtWeth(), 0);
        console.log("ETH back (wei):", back);
    }

    /// @dev 절반을 빼도 남은 포지션의 레버리지는 그대로 3배.
    function test_PartialWithdraw_KeepsLeverage() public {
        _deposit(alice, 2 ether);
        uint256 half = vault.sharesOf(alice) / 2;

        vm.prank(alice);
        uint256 back = vault.withdraw(half);

        assertApproxEqRel(vault.leverage(), 3e18, 1e9, "still 3x");
        assertApproxEqRel(back, 1 ether, 3e15, "about half, minus premiums");
    }

    /*//////////////////////////////////////////////////////////////
                              공정성
    //////////////////////////////////////////////////////////////*/

    /// @dev bob 의 입출금은 alice 의 몫을 바꾸지 않는다 (반올림은 볼트에 유리한 쪽으로 몇 wei).
    function test_TwoUsers_DoNotAffectEachOther() public {
        _deposit(alice, 2 ether);
        uint256 aliceBefore = vault.equityOf(alice);

        _deposit(bob, 1 ether);
        assertApproxEqRel(vault.leverage(), 3e18, 1e9, "still 3x with two users");
        assertApproxEqAbs(vault.equityOf(alice), aliceBefore, 10, "bob's deposit doesn't touch alice");

        uint256 bobBack = _withdrawAll(bob);
        assertGe(vault.equityOf(alice), aliceBefore - 10, "bob's withdrawal doesn't touch alice");

        console.log("bob deposited 1 ETH, got back (wei):", bobBack);
    }

    /// @dev alice 가 혼자 180일 보유한 동안의 손익(carry)은 alice 몫이다.
    ///      그 뒤 들어온 bob 은 그 손익을 나눠 갖지도, 떠안지도 않는다.
    function test_Fairness_LaterDepositorDoesNotShareEarlierCarry() public {
        _deposit(alice, 2 ether);
        vm.warp(block.timestamp + 180 days);
        uint256 aliceAfterCarry = vault.equityOf(alice);

        uint256 bobFlash = vault.flashAmountFor(2 ether);
        _deposit(bob, 2 ether);

        assertApproxEqAbs(vault.equityOf(bob), 2 ether - _premium(bobFlash), 10, "bob starts at his own net deposit");
        assertApproxEqAbs(vault.equityOf(alice), aliceAfterCarry, 10, "alice keeps her carry");

        console.log("alice equity after 180d (wei):", aliceAfterCarry);
        console.log("bob   equity on entry   (wei):", vault.equityOf(bob));
    }

    /*//////////////////////////////////////////////////////////////
                    지분 가격 조작(donation) 방어
    //////////////////////////////////////////////////////////////*/

    /// @dev 공격: 최소 금액으로 먼저 들어간 뒤, Aave 에 onBehalfOf=볼트로 100 WETH 를 직접 예치해
    ///      순자산을 부풀린다. 그 다음 입금자의 지분이 반올림으로 크게 깎이면 공격자가 그 차액을 가져간다.
    ///      가상 지분(1e6) 덕분에 피해자의 손실은 무시할 수준이고, 공격자는 기부한 돈을 되찾지 못한다.
    function test_DonationAttack_DoesNotHurtLaterDepositor() public {
        _deposit(attacker, vault.MIN_DEPOSIT());

        deal(WETH, attacker, 100 ether);
        vm.startPrank(attacker);
        IERC20(WETH).approve(address(POOL), 100 ether);
        POOL.supply(WETH, 100 ether, address(vault), 0); // 볼트 앞으로 직접 예치 = 기부
        vm.stopPrank();

        uint256 victimFlash = vault.flashAmountFor(2 ether);
        _deposit(alice, 2 ether);

        uint256 fair = 2 ether - _premium(victimFlash);
        assertApproxEqRel(vault.equityOf(alice), fair, 1e12, "victim loses < 1e-12 to rounding");

        uint256 attackerOut = _withdrawAll(attacker);
        assertLt(attackerOut, 100 ether + vault.MIN_DEPOSIT(), "attacker does not profit");

        console.log("alice fair equity (wei):", fair);
        console.log("alice actual      (wei):", vault.equityOf(alice));
        console.log("attacker put in 100.01 ETH, got back (wei):", attackerOut);
    }

    /*//////////////////////////////////////////////////////////////
                              입력 검증
    //////////////////////////////////////////////////////////////*/

    function test_RevertWhen_DepositTooSmall() public {
        deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(LeverageVault.DepositTooSmall.selector);
        vault.deposit{value: 0.001 ether}();
    }

    function test_RevertWhen_WithdrawingMoreThanOwned() public {
        uint256 shares = _deposit(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(LeverageVault.InvalidShares.selector);
        vault.withdraw(shares + 1);

        vm.prank(bob);
        vm.expectRevert(LeverageVault.InvalidShares.selector);
        vault.withdraw(1);
    }
}
