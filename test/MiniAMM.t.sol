// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20, CallbackToken} from "./mocks/Mocks.sol";

contract MiniAMMTest is Test {
    MockERC20 internal a;
    MockERC20 internal b;
    MiniAMM internal pool;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal trader = makeAddr("trader");
    address internal constant DEAD = address(0xdEaD);

    function setUp() public {
        a = new MockERC20("Token A", "A");
        b = new MockERC20("Token B", "B");
        pool = new MiniAMM(a, b);

        address[3] memory users = [alice, bob, trader];
        for (uint256 i; i < users.length; i++) {
            a.mint(users[i], 1e30);
            b.mint(users[i], 1e30);
            vm.startPrank(users[i]);
            a.approve(address(pool), type(uint256).max);
            b.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _seed() internal returns (uint256 shares) {
        vm.prank(alice);
        (,, shares) = pool.addLiquidity(1_000_000, 4_000_000, 0);
    }

    // =========================================================
    // Step 1 — math (values computed by hand, see README)
    // =========================================================

    function test_getAmountOut_handComputedValues() public view {
        assertEq(pool.getAmountOut(100, 1000, 1000), 90); // 99_700_000 / 1_099_700
        assertEq(pool.getAmountOut(100_000, 1_000_000, 4_000_000), 362_644); // example from the task
        assertEq(pool.getAmountOut(1000, 1000, 1000), 499); // 997_000_000 / 1_997_000
        assertEq(pool.getAmountOut(500, 2000, 3000), 598); // 1_495_500_000 / 2_498_500
        assertEq(pool.getAmountOut(1, 1000, 1000), 0); // dust rounds to 0, no revert
    }

    function test_getAmountOut_revertsOnZero() public {
        vm.expectRevert();
        pool.getAmountOut(0, 1000, 1000);
        vm.expectRevert();
        pool.getAmountOut(1, 0, 1000);
        vm.expectRevert();
        pool.getAmountOut(1, 1000, 0);
    }

    function test_quote() public {
        assertEq(pool.quote(100, 1000, 4000), 400);
        assertEq(pool.quote(3, 7, 10), 4); // 30 / 7 = 4.28 -> 4 (rounds down)
        vm.expectRevert();
        pool.quote(0, 1, 1);
        vm.expectRevert();
        pool.quote(1, 0, 1);
        vm.expectRevert();
        pool.quote(1, 1, 0);
    }

    // =========================================================
    // Step 2 — add liquidity
    // =========================================================

    function test_firstDeposit_locksMinimumLiquidity() public {
        uint256 shares = _seed();
        assertEq(shares, 1_999_000);
        assertEq(pool.balanceOf(alice), 1_999_000);
        assertEq(pool.balanceOf(DEAD), 1000);
        assertEq(pool.totalSupply(), 2_000_000);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(pool.reserveB(), 4_000_000);
        assertEq(a.balanceOf(address(pool)), 1_000_000);
        assertEq(b.balanceOf(address(pool)), 4_000_000);
    }

    function test_firstDeposit_tooSmallReverts() public {
        vm.prank(alice);
        vm.expectRevert(bytes("insufficient initial liquidity"));
        pool.addLiquidity(1000, 1000, 0); // sqrt = 1000, must be > 1000
    }

    function test_addLiquidity_zeroAmountReverts() public {
        vm.startPrank(alice);
        vm.expectRevert(bytes("zero amount"));
        pool.addLiquidity(0, 1000, 0);
        vm.expectRevert(bytes("zero amount"));
        pool.addLiquidity(1000, 0, 0);
        vm.stopPrank();
    }

    function test_secondDeposit_proportional() public {
        _seed();
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 2_000_000, 0);
        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        assertEq(shares, 1_000_000); // half of 2_000_000 total supply
        assertEq(pool.totalSupply(), 3_000_000);
        assertEq(pool.reserveA(), 1_500_000);
        assertEq(pool.reserveB(), 6_000_000);
    }

    function test_unbalancedDeposit_tooMuchB_excessNotPulled() public {
        _seed();
        uint256 bBefore = b.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(100_000, 9_999_999, 0);
        assertEq(usedA, 100_000);
        assertEq(usedB, 400_000); // optimalB
        assertEq(shares, 200_000);
        assertEq(bBefore - b.balanceOf(bob), 400_000, "only the used B is pulled");
    }

    function test_unbalancedDeposit_tooMuchA_excessNotPulled() public {
        _seed();
        uint256 aBefore = a.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(9_999_999, 400_000, 0);
        assertEq(usedA, 100_000); // optimalA
        assertEq(usedB, 400_000);
        assertEq(shares, 200_000);
        assertEq(aBefore - a.balanceOf(bob), 100_000, "only the used A is pulled");
    }

    function test_addLiquidity_minSharesSlippage() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert(bytes("slippage: shares"));
        pool.addLiquidity(500_000, 2_000_000, 1_000_001);
    }

    function test_addLiquidity_noApproveRevertsWithoutSideEffects() public {
        address eve = makeAddr("eve");
        a.mint(eve, 1e18);
        b.mint(eve, 1e18);
        vm.prank(eve);
        vm.expectRevert();
        pool.addLiquidity(1_000_000, 1_000_000, 0);
        assertEq(pool.totalSupply(), 0);
        assertEq(pool.reserveA(), 0);
        assertEq(a.balanceOf(eve), 1e18);
    }

    // =========================================================
    // Step 3 — remove liquidity
    // =========================================================

    function test_removeLiquidity_partial() public {
        _seed();
        uint256 aBefore = a.balanceOf(alice);
        uint256 bBefore = b.balanceOf(alice);
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1_000_000, 0, 0);
        assertEq(outA, 500_000); // 1e6 * 1e6 / 2e6
        assertEq(outB, 2_000_000); // 1e6 * 4e6 / 2e6
        assertEq(a.balanceOf(alice) - aBefore, outA);
        assertEq(b.balanceOf(alice) - bBefore, outB);
        assertEq(pool.reserveA(), 500_000);
        assertEq(pool.reserveB(), 2_000_000);
        assertEq(pool.totalSupply(), 1_000_000);
    }

    function test_removeLiquidity_lastProvider_poolStaysAlive() public {
        uint256 shares = _seed();
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 0, 0);
        assertEq(outA, 999_500); // 1_999_000 * 1e6 / 2e6
        assertEq(outB, 3_998_000);
        // 1000 locked shares keep a tiny but non-empty pool
        assertEq(pool.totalSupply(), 1000);
        assertEq(pool.reserveA(), 500);
        assertEq(pool.reserveB(), 2000);
        // pool still works: bob can deposit again at the same price
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 s) = pool.addLiquidity(1000, 4000, 0);
        assertEq(usedA, 1000);
        assertEq(usedB, 4000);
        assertEq(s, 2000);
    }

    function test_removeLiquidity_reverts() public {
        _seed();
        vm.startPrank(alice);
        vm.expectRevert(bytes("zero shares"));
        pool.removeLiquidity(0, 0, 0);
        vm.expectRevert(bytes("insufficient liquidity burned"));
        pool.removeLiquidity(1, 0, 0); // 1 * 1e6 / 2e6 = 0
        vm.expectRevert(bytes("slippage: amountA"));
        pool.removeLiquidity(1_000_000, 500_001, 0);
        vm.expectRevert(bytes("slippage: amountB"));
        pool.removeLiquidity(1_000_000, 0, 2_000_001);
        vm.stopPrank();

        vm.prank(bob); // bob has no shares
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1_000_000));
        pool.removeLiquidity(1_000_000, 0, 0);
    }

    // =========================================================
    // Step 4 — swap
    // =========================================================

    function test_swap_AtoB_taskExample() public {
        _seed();
        uint256 kBefore = pool.reserveA() * pool.reserveB();
        vm.prank(trader);
        uint256 out = pool.swap(a, 100_000, 362_644, bob);
        assertEq(out, 362_644);
        assertEq(b.balanceOf(bob), 1e30 + 362_644);
        assertEq(pool.reserveA(), 1_100_000);
        assertEq(pool.reserveB(), 3_637_356);
        uint256 kAfter = pool.reserveA() * pool.reserveB();
        assertEq(kAfter, 4_001_091_600_000);
        assertGt(kAfter, kBefore, "fee stays in the pool");
    }

    function test_swap_BtoA() public {
        _seed();
        uint256 expected = pool.getAmountOut(400_000, 4_000_000, 1_000_000);
        uint256 aBefore = a.balanceOf(trader);
        vm.prank(trader);
        uint256 out = pool.swap(b, 400_000, 0, trader);
        assertEq(out, expected);
        assertEq(a.balanceOf(trader) - aBefore, expected);
        assertEq(pool.reserveB(), 4_400_000);
        assertEq(pool.reserveA(), 1_000_000 - expected);
    }

    function test_swap_minAmountOutSlippage() public {
        _seed();
        vm.prank(trader);
        vm.expectRevert(bytes("slippage: amountOut"));
        pool.swap(a, 100_000, 362_645, trader);
    }

    function test_swap_reverts() public {
        vm.prank(trader);
        vm.expectRevert(bytes("no liquidity"));
        pool.swap(a, 1000, 0, trader);

        _seed();
        MockERC20 c = new MockERC20("C", "C");
        vm.startPrank(trader);
        vm.expectRevert(bytes("invalid token"));
        pool.swap(c, 1000, 0, trader);
        vm.expectRevert(bytes("zero recipient"));
        pool.swap(a, 1000, 0, address(0));
        vm.expectRevert(bytes("insufficient output amount"));
        pool.swap(b, 1, 0, trader); // 1 B -> 0 A
        vm.expectRevert(bytes("insufficient input amount"));
        pool.swap(a, 0, 0, trader);
        vm.stopPrank();
    }

    // =========================================================
    // Step 5 — security
    // =========================================================

    function test_donation_doesNotMovePrice() public {
        _seed();
        uint256 quoteBefore = pool.getAmountOut(10_000, pool.reserveA(), pool.reserveB());
        a.mint(address(pool), 5_000_000); // direct transfer, no function call
        assertEq(pool.reserveA(), 1_000_000);
        vm.prank(trader);
        uint256 out = pool.swap(a, 10_000, 0, trader);
        assertEq(out, quoteBefore);
    }

    function test_reentrancy_callbackTokenCannotReenter() public {
        CallbackToken cb = new CallbackToken();
        MiniAMM p = new MiniAMM(IERC20(address(cb)), a);
        cb.mint(alice, 1e24);
        vm.startPrank(alice);
        cb.approve(address(p), type(uint256).max);
        a.approve(address(p), type(uint256).max);
        p.addLiquidity(1_000_000, 1_000_000, 0);
        vm.stopPrank();
        cb.setAttack(p, a, true);

        uint256 rA = p.reserveA();
        uint256 rB = p.reserveB();
        vm.prank(trader);
        a.approve(address(p), type(uint256).max);
        vm.prank(trader);
        uint256 out = p.swap(a, 100_000, 0, trader); // pool sends CB -> callback fires

        assertTrue(cb.attackAttempted(), "callback fired");
        assertFalse(cb.attackSucceeded(), "re-entrant swap must fail");
        assertEq(
            keccak256(cb.attackRevertData()),
            keccak256(abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector))
        );
        // accounting is exactly one swap
        assertEq(out, p.getAmountOut(100_000, rB, rA));
        assertEq(p.reserveB(), rB + 100_000);
        assertEq(p.reserveA(), rA - out);
        assertEq(cb.balanceOf(address(p)), p.reserveA());
    }

    function test_reentrancy_removeLiquidityUpdatesReservesBeforeTransfer() public {
        CallbackToken cb = new CallbackToken();
        MiniAMM p = new MiniAMM(IERC20(address(cb)), a);
        cb.mint(alice, 1e24);
        vm.startPrank(alice);
        cb.approve(address(p), type(uint256).max);
        a.approve(address(p), type(uint256).max);
        (,, uint256 shares) = p.addLiquidity(1_000_000, 1_000_000, 0);
        vm.stopPrank();
        cb.setAttack(p, a, true);

        vm.prank(alice);
        p.removeLiquidity(shares / 2, 0, 0);
        assertTrue(cb.attackAttempted());
        assertFalse(cb.attackSucceeded());
        assertEq(cb.balanceOf(address(p)), p.reserveA());
        assertEq(a.balanceOf(address(p)), p.reserveB());
    }

    function test_roundingFavoursPool_shareValueNeverDrops() public {
        _seed();
        // value of one share measured as sqrt(k)/supply, scaled
        uint256 v0 = (sqrtK() * 1e18) / pool.totalSupply();
        vm.prank(bob);
        pool.addLiquidity(333_333, 1_333_337, 0);
        vm.prank(trader);
        pool.swap(a, 77_777, 0, trader);
        uint256 bobShares = pool.balanceOf(bob);
        vm.prank(bob);
        pool.removeLiquidity(bobShares / 3, 0, 0);
        uint256 v1 = (sqrtK() * 1e18) / pool.totalSupply();
        assertGe(v1, v0);
    }

    function sqrtK() internal view returns (uint256) {
        uint256 k = pool.reserveA() * pool.reserveB();
        uint256 x = k;
        uint256 y = (x + 1) / 2;
        while (y < x) {
            x = y;
            y = (k / x + x) / 2;
        }
        return x;
    }

    // =========================================================
    // Bonus 1 — getAmountIn
    // =========================================================

    function test_getAmountIn() public {
        assertEq(pool.getAmountIn(90, 1000, 1000), 100);
        assertEq(pool.getAmountIn(362_644, 1_000_000, 4_000_000), 100_000);
        vm.expectRevert();
        pool.getAmountIn(0, 1000, 1000);
        vm.expectRevert();
        pool.getAmountIn(1, 0, 1000);
        vm.expectRevert();
        pool.getAmountIn(1000, 1000, 1000);
    }

    // =========================================================
    // Bonus 2 — sync / skim
    // =========================================================

    function test_sync_acceptsDonation() public {
        _seed();
        a.mint(address(pool), 123);
        b.mint(address(pool), 456);
        vm.prank(bob); // anyone
        pool.sync();
        assertEq(pool.reserveA(), 1_000_123);
        assertEq(pool.reserveB(), 4_000_456);
    }

    function test_skim_sendsExcessOnly() public {
        _seed();
        a.mint(address(pool), 123);
        b.mint(address(pool), 456);
        uint256 aBefore = a.balanceOf(bob);
        uint256 bBefore = b.balanceOf(bob);
        vm.prank(trader); // anyone
        pool.skim(bob);
        assertEq(a.balanceOf(bob) - aBefore, 123);
        assertEq(b.balanceOf(bob) - bBefore, 456);
        assertEq(pool.reserveA(), 1_000_000);
        assertEq(pool.reserveB(), 4_000_000);
        assertEq(a.balanceOf(address(pool)), pool.reserveA());
    }

    // =========================================================
    // Fuzz
    // =========================================================

    /// getAmountOut can never drain the output reserve.
    function testFuzz_getAmountOut_lessThanReserveOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        view
    {
        amountIn = bound(amountIn, 1, 1e36);
        reserveIn = bound(reserveIn, 1, 1e36);
        reserveOut = bound(reserveOut, 1, 1e36);
        assertLt(pool.getAmountOut(amountIn, reserveIn, reserveOut), reserveOut);
    }

    /// Paying getAmountIn(x) always buys at least x.
    function testFuzz_getAmountIn_isEnough(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) public view {
        reserveIn = bound(reserveIn, 1, 1e20);
        reserveOut = bound(reserveOut, 2, 1e20);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        uint256 amountIn = pool.getAmountIn(amountOut, reserveIn, reserveOut);
        assertGe(pool.getAmountOut(amountIn, reserveIn, reserveOut), amountOut);
    }

    /// A real swap never decreases k.
    function testFuzz_swap_kNeverDecreases(uint256 amountIn, bool aToB) public {
        _seed();
        amountIn = bound(amountIn, 1, 1e24);
        uint256 kBefore = pool.reserveA() * pool.reserveB();
        IERC20 tIn = aToB ? IERC20(address(a)) : IERC20(address(b));
        uint256 expected = aToB
            ? pool.getAmountOut(amountIn, pool.reserveA(), pool.reserveB())
            : pool.getAmountOut(amountIn, pool.reserveB(), pool.reserveA());
        vm.assume(expected > 0);
        vm.prank(trader);
        pool.swap(tIn, amountIn, 0, trader);
        assertGe(pool.reserveA() * pool.reserveB(), kBefore);
    }
}
