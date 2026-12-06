// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MiniAMM — a constant-product market maker (Uniswap V2 idea) for ONE pair of tokens (STUDENT STARTER)
/// @notice x * y = k. Liquidity providers deposit both tokens and receive LP shares (this contract IS the LP token).
///         Traders swap one token for the other and pay a 0.3% fee that stays in the pool.
contract MiniAMM is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============================================================
    //  PROVIDED PART (identical to the student starter file)
    // ============================================================
    uint256 public constant MINIMUM_LIQUIDITY = 1000;   // shares locked forever at the first deposit
    address public constant DEAD = address(0xdEaD);     // where the locked shares live
    uint256 public constant FEE_NUMERATOR = 997;        // 0.3% fee  ->  trader keeps 997/1000 of the input
    uint256 public constant FEE_DENOMINATOR = 1000;

    IERC20 public immutable tokenA;
    IERC20 public immutable tokenB;
    uint256 public reserveA;    // the pool's INTERNAL accounting of tokenA (not balanceOf!)
    uint256 public reserveB;

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(address indexed sender, address indexed tokenIn, uint256 amountIn, uint256 amountOut, address indexed to);

    constructor(IERC20 a, IERC20 b) ERC20("MiniAMM LP", "MLP") {
        require(address(a) != address(0) && address(b) != address(0), "zero token");
        require(address(a) != address(b), "identical tokens");
        tokenA = a;
        tokenB = b;
    }

    // ============================================================
    //  YOUR CODE STARTS HERE
    // ============================================================

    // ------------------------------------------------------------
    // STEP 1 — pure math
    // ------------------------------------------------------------

    /// @notice Amount of the other token that keeps the current pool ratio (no fee).
    /// @dev    amountIn * reserveOut / reserveIn, rounded down.
    /// @param amountIn   Amount of the token being priced.
    /// @param reserveIn  Pool reserve of that token.
    /// @param reserveOut Pool reserve of the other token.
    /// @return The equivalent amount of the other token at the current price.
    function quote(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        require(amountIn > 0, "insufficient amount");
        require(reserveIn > 0 && reserveOut > 0, "insufficient liquidity");
        return (amountIn * reserveOut) / reserveIn;
    }

    /// @notice Output amount of a swap with a 0.3% fee on the input (Uniswap V2 formula).
    /// @dev    out = in*997*rOut / (rIn*1000 + in*997), rounded down (in favour of the pool).
    /// @param amountIn   Exact amount of the input token the trader pays.
    /// @param reserveIn  Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token.
    /// @return The amount of the output token the trader receives (may be 0 for dust inputs).
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        require(amountIn > 0, "insufficient input amount");
        require(reserveIn > 0 && reserveOut > 0, "insufficient liquidity");
        uint256 amountInWithFee = amountIn * FEE_NUMERATOR;
        uint256 numerator = amountInWithFee * reserveOut;
        uint256 denominator = reserveIn * FEE_DENOMINATOR + amountInWithFee;
        return numerator / denominator;
    }

    // ------------------------------------------------------------
    // STEP 2 — add liquidity
    // ------------------------------------------------------------

    /// @notice Deposit both tokens and receive LP shares. Approve both tokens to this pool first.
    /// @dev    The first deposit sets the price and locks MINIMUM_LIQUIDITY shares at DEAD.
    ///         Later deposits keep the pool ratio: only the "used" amounts are pulled, the rest stays with the caller.
    /// @param amountADesired Maximum amount of tokenA the caller is willing to deposit.
    /// @param amountBDesired Maximum amount of tokenB the caller is willing to deposit.
    /// @param minShares      Slippage guard: revert if fewer shares would be minted.
    /// @return usedA  Amount of tokenA actually pulled from the caller.
    /// @return usedB  Amount of tokenB actually pulled from the caller.
    /// @return shares LP shares minted to the caller.
    function addLiquidity(uint256 amountADesired, uint256 amountBDesired, uint256 minShares)
        external
        nonReentrant
        returns (uint256 usedA, uint256 usedB, uint256 shares)
    {
        // ---- checks ----
        require(amountADesired > 0 && amountBDesired > 0, "zero amount");

        uint256 supply = totalSupply();
        bool first = supply == 0;

        // ---- calculation ----
        if (first) {
            usedA = amountADesired;
            usedB = amountBDesired;
            uint256 root = Math.sqrt(usedA * usedB);
            require(root > MINIMUM_LIQUIDITY, "insufficient initial liquidity");
            shares = root - MINIMUM_LIQUIDITY;
        } else {
            uint256 optimalB = quote(amountADesired, reserveA, reserveB);
            if (optimalB <= amountBDesired) {
                (usedA, usedB) = (amountADesired, optimalB);
            } else {
                uint256 optimalA = quote(amountBDesired, reserveB, reserveA);
                (usedA, usedB) = (optimalA, amountBDesired);
            }
            shares = Math.min((usedA * supply) / reserveA, (usedB * supply) / reserveB);
        }
        require(shares > 0, "insufficient shares minted");
        require(shares >= minShares, "slippage: shares");

        // ---- interactions in: pull ONLY the used amounts ----
        tokenA.safeTransferFrom(msg.sender, address(this), usedA);
        tokenB.safeTransferFrom(msg.sender, address(this), usedB);

        // ---- effects ----
        if (first) {
            _mint(DEAD, MINIMUM_LIQUIDITY);
        }
        _mint(msg.sender, shares);
        reserveA += usedA;
        reserveB += usedB;

        emit LiquidityAdded(msg.sender, usedA, usedB, shares);
    }

    // ------------------------------------------------------------
    // STEP 3 — remove liquidity
    // ------------------------------------------------------------

    /// @notice Burn LP shares and receive the proportional amount of both tokens.
    /// @dev    Amounts round down (the pool never pays out too much). Reserves are updated before transfers.
    /// @param shares     Number of LP shares to burn.
    /// @param minAmountA Slippage guard: minimum tokenA to receive.
    /// @param minAmountB Slippage guard: minimum tokenB to receive.
    /// @return amountA tokenA sent to the caller.
    /// @return amountB tokenB sent to the caller.
    function removeLiquidity(uint256 shares, uint256 minAmountA, uint256 minAmountB)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB)
    {
        // ---- checks ----
        require(shares > 0, "zero shares");
        uint256 supply = totalSupply();
        amountA = (shares * reserveA) / supply;
        amountB = (shares * reserveB) / supply;
        require(amountA > 0 && amountB > 0, "insufficient liquidity burned");
        require(amountA >= minAmountA, "slippage: amountA");
        require(amountB >= minAmountB, "slippage: amountB");

        // ---- effects ----
        _burn(msg.sender, shares); // reverts if the caller does not own enough shares
        reserveA -= amountA;
        reserveB -= amountB;

        // ---- interactions ----
        tokenA.safeTransfer(msg.sender, amountA);
        tokenB.safeTransfer(msg.sender, amountB);

        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);
    }

    // ------------------------------------------------------------
    // STEP 4 — swap
    // ------------------------------------------------------------

    /// @notice Swap an exact amount of one pool token for as much of the other as the curve allows.
    /// @param tokenIn      tokenA or tokenB — the token the caller pays with (approve it first).
    /// @param amountIn     Exact amount of tokenIn to pay.
    /// @param minAmountOut Slippage guard: revert if the output would be smaller.
    /// @param to           Recipient of the output token.
    /// @return amountOut   Amount of the other token sent to `to`.
    function swap(IERC20 tokenIn, uint256 amountIn, uint256 minAmountOut, address to)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        // ---- checks ----
        bool aToB;
        if (tokenIn == tokenA) {
            aToB = true;
        } else {
            require(tokenIn == tokenB, "invalid token");
        }
        require(to != address(0), "zero recipient");
        require(reserveA > 0 && reserveB > 0, "no liquidity");

        (uint256 reserveIn, uint256 reserveOut) = aToB ? (reserveA, reserveB) : (reserveB, reserveA);
        amountOut = getAmountOut(amountIn, reserveIn, reserveOut);
        require(amountOut > 0, "insufficient output amount");
        require(amountOut >= minAmountOut, "slippage: amountOut");

        IERC20 tokenOut = aToB ? tokenB : tokenA;

        // ---- pull input ----
        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        // ---- effects: reserves updated BEFORE anything leaves the pool ----
        if (aToB) {
            reserveA = reserveIn + amountIn;
            reserveB = reserveOut - amountOut;
        } else {
            reserveB = reserveIn + amountIn;
            reserveA = reserveOut - amountOut;
        }

        // ---- interactions: send output ----
        tokenOut.safeTransfer(to, amountOut);

        emit Swap(msg.sender, address(tokenIn), amountIn, amountOut, to);
    }

    // ------------------------------------------------------------
    // STEP 5 — security: every state-changing function above (and sync/skim below) is `nonReentrant`
    // and follows checks -> effects -> interactions (reserves are updated before tokens leave the pool).
    // ------------------------------------------------------------

    // ------------------------------------------------------------
    // BONUS 1 — getAmountIn
    // ------------------------------------------------------------

    /// @notice Input amount required to receive exactly `amountOut` (inverse of getAmountOut).
    /// @dev    reserveIn*amountOut*1000 / ((reserveOut-amountOut)*997) + 1 — rounds UP, in favour of the pool.
    /// @param amountOut  Exact amount of the output token wanted.
    /// @param reserveIn  Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token.
    /// @return The amount of the input token the trader has to pay.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        require(amountOut > 0, "insufficient output amount");
        require(reserveIn > 0, "insufficient liquidity");
        require(amountOut < reserveOut, "insufficient liquidity");
        uint256 numerator = reserveIn * amountOut * FEE_DENOMINATOR;
        uint256 denominator = (reserveOut - amountOut) * FEE_NUMERATOR;
        return numerator / denominator + 1;
    }

    // ------------------------------------------------------------
    // BONUS 2 — donations
    // ------------------------------------------------------------

    /// @notice Set the reserves to the pool's real token balances (accept donations into the pool). Callable by anyone.
    function sync() external nonReentrant {
        reserveA = tokenA.balanceOf(address(this));
        reserveB = tokenB.balanceOf(address(this));
    }

    /// @notice Send any tokens above the reserves (donations) to `to`. Reserves are not changed. Callable by anyone.
    /// @param to Recipient of the excess tokens.
    function skim(address to) external nonReentrant {
        uint256 excessA = tokenA.balanceOf(address(this)) - reserveA;
        uint256 excessB = tokenB.balanceOf(address(this)) - reserveB;
        if (excessA > 0) tokenA.safeTransfer(to, excessA);
        if (excessB > 0) tokenB.safeTransfer(to, excessB);
    }
}
