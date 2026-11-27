// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {MultiSigWallet} from "../src/MultiSig.sol";

/*//////////////////////////////////////////////////////////////
                        HELPER CONTRACTS
//////////////////////////////////////////////////////////////*/

/// @dev A plain contract the wallet can call. Lets us prove that the wallet
///      forwards BOTH `value` (ether) and `data` (the encoded function call).
contract Target {
    uint256 public value;
    uint256 public totalReceived;

    function setValue(uint256 _value) external payable {
        value = _value;
        totalReceived += msg.value;
    }

    /// @dev Used to show what happens when the inner call fails.
    function boom() external pure {
        revert("target exploded");
    }
}

/// @dev An owner that tries to re-enter `executeTransaction` while it is still
///      receiving ether from that very transaction. Used to demonstrate why the
///      wallet sets `executed = true` BEFORE making the external call.
contract ReentrantOwner {
    MultiSigWallet public wallet;
    uint256 public txIndex;
    bool public armed;
    bool public reentryAttempted;
    bool public reentrySucceeded;

    function setWallet(MultiSigWallet _wallet) external {
        wallet = _wallet;
    }

    /// @dev Armed separately so the earlier setup steps don't trigger the
    ///      re-entrancy -- we only want it to fire during execution.
    function arm(uint256 _txIndex) external {
        armed = true;
        txIndex = _txIndex;
    }

    function submit(address to, uint256 value, bytes calldata data) external {
        wallet.submitTransaction(to, value, data);
    }

    function confirm(uint256 _txIndex) external {
        wallet.confirmTransaction(_txIndex);
    }

    function execute(uint256 _txIndex) external {
        wallet.executeTransaction(_txIndex);
    }

    receive() external payable {
        if (!armed) return;
        reentryAttempted = true;
        // Low-level call so a revert here does NOT bubble up and kill the
        // outer transaction -- we just record whether it worked.
        (bool ok,) = address(wallet).call(
            abi.encodeCall(MultiSigWallet.executeTransaction, (txIndex))
        );
        reentrySucceeded = ok;
    }
}

/*//////////////////////////////////////////////////////////////
                            TEST SUITE
//////////////////////////////////////////////////////////////*/

contract MultiSigWalletTest is Test {
    MultiSigWallet internal wallet;
    Target internal target;

    // The three signers. 2-of-3 is the classic multisig setup.
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal mallory = makeAddr("mallory"); // NOT an owner

    address[] internal owners;

    uint256 internal constant REQUIRED = 2;

    // Events must be re-declared here so `vm.expectEmit` can reference them.
    event Deposit(address indexed sender, uint256 amount, uint256 balance);
    event SubmitTransaction(
        address indexed owner,
        uint256 indexed txIndex,
        address indexed to,
        uint256 value,
        bytes data
    );
    event ConfirmTransaction(address indexed owner, uint256 indexed txIndex);
    event RevokeConfirmation(address indexed owner, uint256 indexed txIndex);
    event ExecuteTransaction(address indexed owner, uint256 indexed txIndex);

    function setUp() public {
        owners = [alice, bob, carol];
        wallet = new MultiSigWallet(owners, REQUIRED);
        target = new Target();

        // Give the wallet 10 ether to spend, and give owners gas money.
        vm.deal(address(wallet), 10 ether);
        vm.deal(alice, 1 ether);
        vm.deal(bob, 1 ether);
        vm.deal(carol, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                        1. DEPLOYMENT / CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_Deployment_RecordsOwnersAndThreshold() public view {
        address[] memory got = wallet.getOwners();

        assertEq(got.length, 3, "should have 3 owners");
        assertEq(got[0], alice);
        assertEq(got[1], bob);
        assertEq(got[2], carol);

        // The constructor keeps TWO structures in sync: the `owners` array (for
        // enumeration) and the `isOwner` mapping (for O(1) permission checks).
        assertTrue(wallet.isOwner(alice));
        assertTrue(wallet.isOwner(bob));
        assertTrue(wallet.isOwner(carol));
        assertFalse(wallet.isOwner(mallory));

        assertEq(wallet.numConfirmationsRequired(), REQUIRED);
        assertEq(wallet.getTransactionCount(), 0, "starts with no transactions");
    }

    function test_RevertWhen_NoOwnersGiven() public {
        address[] memory empty = new address[](0);
        vm.expectRevert("owners required");
        new MultiSigWallet(empty, 1);
    }

    function test_RevertWhen_ThresholdIsZero() public {
        // A threshold of 0 would let anyone execute anything immediately.
        vm.expectRevert("invalid number of required confirmations");
        new MultiSigWallet(owners, 0);
    }

    function test_RevertWhen_ThresholdExceedsOwnerCount() public {
        // 4-of-3 could never be satisfied -- funds would be locked forever.
        vm.expectRevert("invalid number of required confirmations");
        new MultiSigWallet(owners, 4);
    }

    function test_RevertWhen_OwnerIsZeroAddress() public {
        address[] memory bad = new address[](2);
        bad[0] = alice;
        bad[1] = address(0);

        vm.expectRevert("invalid owner");
        new MultiSigWallet(bad, 1);
    }

    function test_RevertWhen_OwnerIsDuplicated() public {
        // Without this check, one person holding `alice` could confirm twice
        // and single-handedly reach a 2-of-3 threshold.
        address[] memory bad = new address[](3);
        bad[0] = alice;
        bad[1] = bob;
        bad[2] = alice;

        vm.expectRevert("owner not unique");
        new MultiSigWallet(bad, 2);
    }

    /*//////////////////////////////////////////////////////////////
                            2. RECEIVING ETHER
    //////////////////////////////////////////////////////////////*/

    function test_Deposit_AnyoneCanFundTheWallet() public {
        uint256 before = address(wallet).balance;

        // `receive()` has no `onlyOwner` -- deposits are open to everyone.
        vm.deal(mallory, 5 ether);
        vm.prank(mallory);

        vm.expectEmit(true, false, false, true);
        emit Deposit(mallory, 5 ether, before + 5 ether);

        (bool ok,) = address(wallet).call{value: 5 ether}("");
        assertTrue(ok);

        assertEq(address(wallet).balance, before + 5 ether);
    }

    function testFuzz_Deposit_WorksForAnyAmount(uint96 amount) public {
        uint256 before = address(wallet).balance;
        vm.deal(mallory, amount);

        vm.prank(mallory);
        (bool ok,) = address(wallet).call{value: amount}("");

        assertTrue(ok);
        assertEq(address(wallet).balance, before + amount);
    }

    /*//////////////////////////////////////////////////////////////
                        3. SUBMITTING A TRANSACTION
    //////////////////////////////////////////////////////////////*/

    function test_Submit_StoresProposalWithZeroConfirmations() public {
        bytes memory data = abi.encodeCall(Target.setValue, (uint256(42)));

        vm.prank(alice);
        vm.expectEmit(true, true, true, true);
        emit SubmitTransaction(alice, 0, address(target), 1 ether, data);
        wallet.submitTransaction(address(target), 1 ether, data);

        assertEq(wallet.getTransactionCount(), 1);

        (
            address to,
            uint256 value,
            bytes memory storedData,
            bool executed,
            uint256 numConfirmations
        ) = wallet.getTransaction(0);

        assertEq(to, address(target));
        assertEq(value, 1 ether);
        assertEq(storedData, data);
        assertFalse(executed);

        // KEY POINT: submitting is NOT confirming. The proposer still has to
        // call `confirmTransaction` separately.
        assertEq(numConfirmations, 0, "submit does not auto-confirm");
        assertFalse(wallet.isConfirmed(0, alice));
    }

    function test_RevertWhen_NonOwnerSubmits() public {
        vm.prank(mallory);
        vm.expectRevert("not owner");
        wallet.submitTransaction(address(target), 0, "");
    }

    function test_Submit_IndexesIncrementSequentially() public {
        vm.startPrank(alice);
        wallet.submitTransaction(address(target), 0, "");
        wallet.submitTransaction(address(target), 0, "");
        wallet.submitTransaction(address(target), 0, "");
        vm.stopPrank();

        assertEq(wallet.getTransactionCount(), 3);
    }

    /*//////////////////////////////////////////////////////////////
                            4. CONFIRMING
    //////////////////////////////////////////////////////////////*/

    /// @dev Shared setup: alice proposes sending 1 ether to the target.
    function _submitSimpleTx() internal returns (uint256 txIndex) {
        txIndex = wallet.getTransactionCount();
        vm.prank(alice);
        wallet.submitTransaction(
            address(target), 1 ether, abi.encodeCall(Target.setValue, (uint256(42)))
        );
    }

    function test_Confirm_IncrementsCountAndMarksSigner() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        vm.expectEmit(true, true, false, false);
        emit ConfirmTransaction(alice, txIndex);
        wallet.confirmTransaction(txIndex);

        (,,,, uint256 confirmations) = wallet.getTransaction(txIndex);
        assertEq(confirmations, 1);
        assertTrue(wallet.isConfirmed(txIndex, alice));

        // Bob has not signed yet.
        assertFalse(wallet.isConfirmed(txIndex, bob));
    }

    function test_RevertWhen_SameOwnerConfirmsTwice() public {
        uint256 txIndex = _submitSimpleTx();

        vm.startPrank(alice);
        wallet.confirmTransaction(txIndex);

        // The `notConfirmed` modifier stops double-counting one signature.
        vm.expectRevert("tx already confirmed");
        wallet.confirmTransaction(txIndex);
        vm.stopPrank();
    }

    function test_RevertWhen_NonOwnerConfirms() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(mallory);
        vm.expectRevert("not owner");
        wallet.confirmTransaction(txIndex);
    }

    function test_RevertWhen_ConfirmingNonexistentTx() public {
        // Nothing submitted yet, so index 0 is out of bounds.
        vm.prank(alice);
        vm.expectRevert("tx does not exist");
        wallet.confirmTransaction(0);
    }

    /*//////////////////////////////////////////////////////////////
                            5. REVOKING
    //////////////////////////////////////////////////////////////*/

    function test_Revoke_DecrementsCountAndClearsFlag() public {
        uint256 txIndex = _submitSimpleTx();

        vm.startPrank(alice);
        wallet.confirmTransaction(txIndex);

        vm.expectEmit(true, true, false, false);
        emit RevokeConfirmation(alice, txIndex);
        wallet.revokeConfirmation(txIndex);
        vm.stopPrank();

        (,,,, uint256 confirmations) = wallet.getTransaction(txIndex);
        assertEq(confirmations, 0, "confirmation count rolled back");
        assertFalse(wallet.isConfirmed(txIndex, alice));
    }

    function test_Revoke_CanDropBelowThresholdAndBlockExecution() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);
        // 2 of 2 required -- executable right now.

        // Bob changes his mind before anyone executes.
        vm.prank(bob);
        wallet.revokeConfirmation(txIndex);

        vm.prank(alice);
        vm.expectRevert("cannot execute tx");
        wallet.executeTransaction(txIndex);
    }

    function test_RevertWhen_RevokingSomethingNeverConfirmed() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        vm.expectRevert("tx not confirmed");
        wallet.revokeConfirmation(txIndex);
    }

    /*//////////////////////////////////////////////////////////////
                            6. EXECUTING
    //////////////////////////////////////////////////////////////*/

    function test_Execute_ForwardsEtherAndCallData() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);

        uint256 walletBalanceBefore = address(wallet).balance;

        vm.prank(carol); // ANY owner may execute -- not only the confirmers.
        vm.expectEmit(true, true, false, false);
        emit ExecuteTransaction(carol, txIndex);
        wallet.executeTransaction(txIndex);

        // The ether moved...
        assertEq(address(wallet).balance, walletBalanceBefore - 1 ether);
        assertEq(address(target).balance, 1 ether);
        assertEq(target.totalReceived(), 1 ether);

        // ...and the encoded function call ran on the target.
        assertEq(target.value(), 42, "calldata was executed, not just ether sent");

        (,,, bool executed,) = wallet.getTransaction(txIndex);
        assertTrue(executed);
    }

    function test_Execute_PlainEtherTransferToEOA() public {
        // Empty `data` + a non-contract `to` is just a plain ether transfer.
        vm.prank(alice);
        wallet.submitTransaction(mallory, 3 ether, "");

        vm.prank(alice);
        wallet.confirmTransaction(0);
        vm.prank(bob);
        wallet.confirmTransaction(0);

        uint256 before = mallory.balance;
        vm.prank(alice);
        wallet.executeTransaction(0);

        assertEq(mallory.balance, before + 3 ether);
    }

    function test_RevertWhen_ExecutingBelowThreshold() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex); // only 1 of 2

        vm.prank(alice);
        vm.expectRevert("cannot execute tx");
        wallet.executeTransaction(txIndex);
    }

    function test_RevertWhen_ExecutingTwice() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);

        vm.prank(alice);
        wallet.executeTransaction(txIndex);

        // The `notExecuted` modifier makes execution one-shot.
        vm.prank(bob);
        vm.expectRevert("tx already executed");
        wallet.executeTransaction(txIndex);
    }

    function test_RevertWhen_NonOwnerExecutes() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);

        vm.prank(mallory);
        vm.expectRevert("not owner");
        wallet.executeTransaction(txIndex);
    }

    function test_RevertWhen_InnerCallReverts_AndNothingIsPersisted() public {
        vm.prank(alice);
        wallet.submitTransaction(address(target), 0, abi.encodeCall(Target.boom, ()));

        vm.prank(alice);
        wallet.confirmTransaction(0);
        vm.prank(bob);
        wallet.confirmTransaction(0);

        vm.prank(alice);
        vm.expectRevert("tx failed"); // generic message; the inner reason is swallowed
        wallet.executeTransaction(0);

        // Because the whole transaction reverted, `executed = true` was rolled
        // back too -- the proposal can be retried later.
        (,,, bool executed,) = wallet.getTransaction(0);
        assertFalse(executed, "failed execution does not burn the proposal");
    }

    function test_RevertWhen_RevokingAfterExecution() public {
        uint256 txIndex = _submitSimpleTx();

        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);
        vm.prank(alice);
        wallet.executeTransaction(txIndex);

        vm.prank(alice);
        vm.expectRevert("tx already executed");
        wallet.revokeConfirmation(txIndex);
    }

    /*//////////////////////////////////////////////////////////////
                        7. SECURITY PROPERTY: REENTRANCY
    //////////////////////////////////////////////////////////////*/

    function test_Reentrancy_IsBlockedByTheExecutedFlag() public {
        // Build a fresh 2-of-2 wallet whose owner is a malicious contract.
        ReentrantOwner attacker = new ReentrantOwner();

        address[] memory evilOwners = new address[](2);
        evilOwners[0] = address(attacker);
        evilOwners[1] = bob;

        MultiSigWallet victim = new MultiSigWallet(evilOwners, 2);
        vm.deal(address(victim), 10 ether);

        // Propose paying 1 ether to the attacker, then confirm with both owners.
        attacker.setWallet(victim);
        attacker.submit(address(attacker), 1 ether, "");
        attacker.confirm(0);
        vm.prank(bob);
        victim.confirmTransaction(0);

        attacker.arm(0);
        attacker.execute(0);

        // `executeTransaction` sets `executed = true` BEFORE the external call
        // (checks-effects-interactions), so the re-entrant call hits the
        // `notExecuted` modifier and fails.
        assertTrue(attacker.reentryAttempted(), "attacker did try to re-enter");
        assertFalse(attacker.reentrySucceeded(), "re-entry must fail");
        assertEq(address(attacker).balance, 1 ether, "paid exactly once");
        assertEq(address(victim).balance, 9 ether);
    }

    /*//////////////////////////////////////////////////////////////
                        8. NARRATED END-TO-END WALKTHROUGH
    //////////////////////////////////////////////////////////////*/

    /// @dev Run with `forge test --match-test test_Walkthrough -vv` to read the
    ///      console output as a story of the whole 2-of-3 flow.
    function test_Walkthrough_FullLifecycle() public {
        console.log("=== 2-of-3 MultiSig walkthrough ===");
        console.log("wallet balance:", address(wallet).balance / 1e18, "ether");
        console.log("owners:", wallet.getOwners().length);
        console.log("confirmations required:", wallet.numConfirmationsRequired());

        console.log("\n-- step 1: alice proposes paying 2 ether to carol --");
        vm.prank(alice);
        wallet.submitTransaction(carol, 2 ether, "");
        uint256 txIndex = 0;
        (,,,, uint256 confirmations) = wallet.getTransaction(txIndex);
        console.log("tx count:", wallet.getTransactionCount());
        console.log("confirmations so far:", confirmations);

        console.log("\n-- step 2: alice signs her own proposal --");
        vm.prank(alice);
        wallet.confirmTransaction(txIndex);
        (,,,, confirmations) = wallet.getTransaction(txIndex);
        console.log("confirmations:", confirmations, "/ 2 -- not enough yet");

        console.log("\n-- step 3: carol tries to execute too early --");
        vm.prank(carol);
        try wallet.executeTransaction(txIndex) {
            console.log("executed (unexpected!)");
        } catch Error(string memory reason) {
            console.log("blocked:", reason);
        }

        console.log("\n-- step 4: bob signs, reaching the threshold --");
        vm.prank(bob);
        wallet.confirmTransaction(txIndex);
        (,,,, confirmations) = wallet.getTransaction(txIndex);
        console.log("confirmations:", confirmations, "/ 2 -- ready");

        console.log("\n-- step 5: carol executes --");
        uint256 carolBefore = carol.balance;
        vm.prank(carol);
        wallet.executeTransaction(txIndex);
        console.log("carol gained (wei):", carol.balance - carolBefore);
        console.log("wallet balance now:", address(wallet).balance / 1e18, "ether");

        console.log("\n-- step 6: replay is impossible --");
        vm.prank(alice);
        try wallet.executeTransaction(txIndex) {
            console.log("executed again (unexpected!)");
        } catch Error(string memory reason) {
            console.log("blocked:", reason);
        }

        assertEq(carol.balance, carolBefore + 2 ether);
        assertEq(address(wallet).balance, 8 ether);
    }
}
