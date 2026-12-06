# MiniAMM

[Русская версия / Russian version](README.ru.md)

A minimal constant-product automated market maker (x · y = k, Uniswap V2 style) for a single token pair, written in Solidity 0.8 with OpenZeppelin and tested with Foundry. It's a learning and portfolio project that shows how AMM pricing, LP shares, slippage protection and re-entrancy safety work in code.

![tests](https://github.com/trapswager/mini-amm/actions/workflows/test.yml/badge.svg)

## Features

| Function | What it does |
|---|---|
| `addLiquidity(aDesired, bDesired, minShares)` | Deposit both tokens and receive LP shares (the pool itself is the ERC-20 LP token). Only the amounts that match the pool ratio are pulled. |
| `removeLiquidity(shares, minA, minB)` | Burn shares and get your proportional part of both reserves back |
| `swap(tokenIn, amountIn, minOut, to)` | Exact-input swap with a 0.3% fee that stays in the pool |
| `quote`, `getAmountOut`, `getAmountIn` | Pure pricing helpers |
| `sync()`, `skim(to)` | Handle tokens donated straight to the pool address |

### How it differs from Uniswap V2

To be clear about scope, this is a simplified version.

- **One pool only.** There is no factory, no router and no multi-hop paths. The pool contract is the entry point and pulls tokens with `transferFrom`. Uniswap V2 instead expects tokens to be sent first and then checks balances.
- **No flash swaps.** Output is sent only after the input has been received.
- **No price oracle.** There are no `price0CumulativeLast` / TWAP accumulators.
- **No protocol fee** (`feeTo`). The whole 0.3% goes to liquidity providers.
- Reserves are stored as `uint256` and updated in internal accounting, not packed into `uint112` with a timestamp.

## The math

### Deriving `getAmountOut` from x · y = k

Let the reserves be `x` (input token) and `y` (output token). A trader pays `Δx`. Only `γ·Δx` with `γ = 997/1000` counts towards the curve, because the 0.3% fee stays in the pool. The product must not decrease:

```
(x + γΔx) · (y − Δy) = x · y
y − Δy = x·y / (x + γΔx)
Δy     = y − x·y / (x + γΔx)
Δy     = y·(x + γΔx − x) / (x + γΔx)
Δy     = γΔx · y / (x + γΔx)
```

Multiply the numerator and the denominator by 1000 to stay in integers:

```
amountOut = amountIn·997·reserveOut / (reserveIn·1000 + amountIn·997)     (rounded down)
```

Rounding down means the pool always keeps the leftover wei, so `k` can only grow. The fee part `0.003·Δx` is added to the reserves but was not counted in the curve, so after every swap `k_new > k_old`.

**Hand-checked values** (used in `test_getAmountOut_handComputedValues`):

| amountIn | reserveIn | reserveOut | calculation | out |
|---|---|---|---|---|
| 100 | 1 000 | 1 000 | 99 700 000 / 1 099 700 | **90** |
| 100 000 | 1 000 000 | 4 000 000 | 398 800 000 000 000 / 1 099 700 000 | **362 644** |
| 1 000 | 1 000 | 1 000 | 997 000 000 / 1 997 000 | **499** |
| 500 | 2 000 | 3 000 | 1 495 500 000 / 2 498 500 | **598** |
| 1 | 1 000 | 1 000 | 997 000 / 1 000 997 | **0** |

**Inverse (`getAmountIn`).** Solving the same equation for `Δx` gives `Δx = x·Δy·1000 / ((y − Δy)·997)`. The code adds `+1` so the result rounds **up**, in favour of the pool. Example: `getAmountIn(90, 1000, 1000) = 100`.

### Price impact: big trades move the price more

Pool: 1 000 000 A / 4 000 000 B, so the spot price is **4 B per A**. The table shows what selling A gets you:

| A sold | % of reserveA | B received | avg. price (B/A) | vs. spot |
|---:|---:|---:|---:|---:|
| 1 000 | 0.1% | 3 984 | 3.984 | −0.40% |
| 10 000 | 1% | 39 486 | 3.949 | −1.29% |
| 50 000 | 5% | 189 931 | 3.799 | −5.03% |
| 100 000 | 10% | 362 644 | 3.626 | −9.34% |
| 250 000 | 25% | 798 078 | 3.192 | −20.19% |
| 500 000 | 50% | 1 330 663 | 2.661 | −33.47% |
| 1 000 000 | 100% | 1 996 995 | 1.997 | −50.08% |
| 2 000 000 | 200% | 2 663 994 | 1.332 | −66.70% |

```
avg price (B per A)
4.0 |*  *
3.5 |      *   *
3.0 |              *
2.5 |                  *
2.0 |                        *
1.5 |                               *
1.0 +---------------------------------------
     0.1% 1%  5%  10%  25%  50%  100% 200%   trade size (% of reserveA)
```

At 0.1% of the reserve, the only cost is basically the 0.3% fee. At 10% you lose about 9%, and even an infinitely large trade can never drain the pool (`getAmountOut < reserveOut` is fuzz-tested).

### LP shares

- **First deposit:** `shares = sqrt(a · b)`. `MINIMUM_LIQUIDITY = 1000` of them are minted to `0xdEaD` forever. Example: depositing `(1 000 000, 4 000 000)` gives 2 000 000 shares, of which 1 999 000 go to the provider.
- **Later deposits:** `shares = min(usedA·supply/reserveA, usedB·supply/reserveB)`. Only the amounts that match the current ratio are pulled, and the rest stays in the caller's wallet.
- **Withdrawals:** `amount = shares · reserve / supply`, rounded down.

## Security model

| Risk | What it is | How it is handled here |
|---|---|---|
| **Slippage / front-running** | The price can move between signing and inclusion, because of other trades or a sandwich bot. | Every state-changing function takes a user limit: `minShares`, `minAmountA/B`, `minAmountOut`. If the pool would give less, the transaction reverts. |
| **Re-entrancy** | A token with transfer hooks (like ERC-777) calls back into the pool during a transfer and trades at a stale price. | Two layers. (1) `nonReentrant` on `addLiquidity`, `removeLiquidity`, `swap`, `sync`, `skim`. (2) Checks → Effects → Interactions: reserves are updated **before** any token leaves the pool. Tested with `CallbackToken`, which re-enters on every outgoing transfer. |
| **Share inflation attack** | The first depositor mints 1 wei of shares, donates a lot of tokens, and later depositors' shares round down to 0. | 1000 shares are burned to `0xdEaD` on the first deposit. Deposits that would mint 0 shares revert. Donations do not change the reserves at all, because the price is computed from internal `reserveA/B`, not from `balanceOf`. |
| **Price manipulation by donation** | Sending tokens directly to the pool to move the price. | Reserves are internal accounting, so donations are ignored until someone calls `sync()`. `skim()` lets anyone take the excess out. |
| **Rounding** | Pool slowly leaking value through rounding errors. | Every division rounds in favour of the pool: `getAmountOut` and withdrawals round down, `getAmountIn` rounds up. A test checks that the value per share (`sqrt(k)/supply`) never decreases. |
| **Overflow** | | Solidity 0.8 checked arithmetic. Multiplication always happens before division. |
| **Bad token transfers** | Tokens that return `false` instead of reverting. | `SafeERC20` everywhere. A missing approval or balance reverts the whole transaction with no side effects (tested). |

There is no owner and no admin function. Nobody can pause the pool, change the fee or take liquidity providers' funds.

## Known limitations

- **Fee-on-transfer and rebasing tokens are not supported.** The pool assumes it receives exactly `amountIn`, and that balances only change through its own transfers.
- **Sandwich attacks** are only limited by the user's `minAmountOut`. There is no commit-reveal and no private mempool.
- There is no deadline parameter, so a pending transaction can be mined much later (within the slippage limit).
- There is no TWAP oracle. Spot reserves must not be used as a price oracle by other contracts, because they can be moved within one transaction.
- Single pair only, no router, no flash swaps.
- Not audited. This is an educational project.

## Run it

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone --recursive https://github.com/trapswager/mini-amm
cd mini-amm
forge build
forge test            # 31 tests: unit, fuzz (1000 runs each), invariant (256 runs x 50 calls)
forge coverage --no-match-coverage "test|lib"
```

### Test results

```
Ran 2 test suites: 31 tests passed, 0 failed, 0 skipped (31 total tests)

| File            | % Lines         | % Statements      | % Branches     | % Funcs       |
| src/MiniAMM.sol | 100.00% (91/91) | 100.00% (104/104) | 94.55% (52/55) | 100.00% (9/9) |
```

What the tests cover (`test/MiniAMM.t.sol`, `test/MiniAMM.invariant.t.sol`):

- `getAmountOut` on 5 hand-computed values, `quote`, `getAmountIn`, revert cases
- first deposit (locked liquidity), proportional deposit, unbalanced deposits in both directions (excess is **not** pulled), `minShares`
- partial withdrawal, the last provider withdrawing (the pool stays usable), slippage and insufficient-shares reverts
- swaps A→B (task example: reserves `1 100 000 / 3 637 356`, `k` grows) and B→A, `minAmountOut`, invalid token, zero recipient, empty pool
- donations don't move the price, `sync`, `skim`
- re-entrancy through a callback token on `swap` and `removeLiquidity`
- **fuzz:** `getAmountOut < reserveOut`, `getAmountIn` always buys enough, a swap never decreases `k`
- **invariants** (random swaps and donations): `reserveA·reserveB` never decreases, balances ≥ reserves, swaps never change the LP supply

## Project layout

```
src/MiniAMM.sol                  the pool
test/MiniAMM.t.sol               unit + fuzz tests
test/MiniAMM.invariant.t.sol     invariant tests with a swap handler
test/mocks/Mocks.sol             mintable ERC-20 and a re-entrant callback token
.github/workflows/test.yml       CI: forge build + forge test
```

## License

MIT
