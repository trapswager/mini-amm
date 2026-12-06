// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// @notice Random traders hit the pool with swaps in both directions (plus donations).
contract SwapHandler is Test {
    MiniAMM public pool;
    MockERC20 public a;
    MockERC20 public b;
    address public trader = makeAddr("handlerTrader");

    uint256 public swaps;
    bool public kEverDecreased;

    constructor(MiniAMM pool_, MockERC20 a_, MockERC20 b_) {
        pool = pool_;
        a = a_;
        b = b_;
        a.mint(trader, 1e40);
        b.mint(trader, 1e40);
        vm.startPrank(trader);
        a.approve(address(pool), type(uint256).max);
        b.approve(address(pool), type(uint256).max);
        vm.stopPrank();
    }

    function swap(uint256 amountIn, bool aToB) external {
        uint256 rA = pool.reserveA();
        uint256 rB = pool.reserveB();
        amountIn = bound(amountIn, 1, 1e30);
        uint256 out = aToB ? pool.getAmountOut(amountIn, rA, rB) : pool.getAmountOut(amountIn, rB, rA);
        if (out == 0) return; // would revert by design

        uint256 kBefore = rA * rB;
        vm.prank(trader);
        pool.swap(aToB ? IERC20(address(a)) : IERC20(address(b)), amountIn, out, trader);
        if (pool.reserveA() * pool.reserveB() < kBefore) kEverDecreased = true;
        swaps++;
    }

    /// Someone sends tokens straight to the pool: reserves (and price) must not change.
    function donate(uint256 amount, bool toA) external {
        amount = bound(amount, 1, 1e30);
        (toA ? a : b).mint(address(pool), amount);
    }
}

contract MiniAMMInvariantTest is Test {
    MiniAMM internal pool;
    MockERC20 internal a;
    MockERC20 internal b;
    SwapHandler internal handler;
    uint256 internal k0;

    function setUp() public {
        a = new MockERC20("A", "A");
        b = new MockERC20("B", "B");
        pool = new MiniAMM(a, b);

        a.mint(address(this), 1e24);
        b.mint(address(this), 4e24);
        a.approve(address(pool), type(uint256).max);
        b.approve(address(pool), type(uint256).max);
        pool.addLiquidity(1e24, 4e24, 0);
        k0 = pool.reserveA() * pool.reserveB();

        handler = new SwapHandler(pool, a, b);
        targetContract(address(handler));
    }

    /// x * y never goes below its starting value, whatever sequence of swaps happened.
    function invariant_kNeverDecreases() public view {
        assertGe(pool.reserveA() * pool.reserveB(), k0);
        assertFalse(handler.kEverDecreased());
    }

    /// The pool always actually holds at least what its accounting says.
    function invariant_balancesCoverReserves() public view {
        assertGe(a.balanceOf(address(pool)), pool.reserveA());
        assertGe(b.balanceOf(address(pool)), pool.reserveB());
    }

    /// Swaps never mint or burn LP shares.
    function invariant_supplyUnchangedBySwaps() public view {
        assertEq(pool.totalSupply(), 2e24);
    }
}
