# Review request: Executor.sol (flash-loan arbitrage executor, ~320 lines)

We are asking for an independent, free review of one small Solidity contract before it is deployed on Ethereum
mainnet with a deliberately tiny amount at risk. Any finding helps, including "this looks fine to me", and so does a
pointer to something we did not think of.

## What it is

`src/Executor.sol` takes a flash loan (Morpho Blue, Balancer V2 or Aave V3), swaps through a closed route of
Uniswap V2-style pairs and Uniswap V3 pools, repays the loan, and sends the profit to the owner, all in one
transaction. It reverts unless the profit is at least `minProfit`. It holds no funds between transactions.

Roles:

- **Owner** (an offline device): sets the executor, the pool and token allowlists, pauses and unpauses, moves
  ownership in two steps, and rescues stray tokens (to itself only).
- **Executor** (a hot key on a server): may call `execute(plan)` and `setPaused(true)`, nothing else.
- **Anyone else:** nothing.

The intended safety properties are listed at the top of `src/Executor.sol` (six of them). `THREAT_MODEL.md` lists
the threats considered and what the contract does not protect against.

## What we would most like checked

1. **Callbacks.** Can any flash-loan or swap callback be entered by someone other than the expected lender or
   pool, outside this contract's own `execute`, or with a plan other than the one `execute` sent?
2. **Value leaving the contract.** Is there any path where tokens go anywhere except back to the lender, to the
   pools on the route, or to the owner?
3. **The profit check.** Can a trade complete while the owner receives less than `minProfit`, or while the lender
   is left unpaid?
4. **Access control.** Can the executor key, or a stranger, do more than the roles above?
5. **Token quirks.** Fee-on-transfer, non-standard return values (USDT-style), rebasing tokens: what breaks if one
   is allowlisted by mistake?
6. **V3 swaps.** Are price limits, partial fills and the sign handling in `uniswapV3SwapCallback` right?

Out of scope: profitability, MEV strategy, and the off-chain engine.

## How to build and test

Requires Foundry. After cloning:

```
forge install foundry-rs/forge-std --no-git
forge test                               # unit and fuzz tests against mocks (no network)
FORK=true ETH_RPC_URL=<any mainnet RPC> forge test --match-contract "ForkTest|OwnerRehearsal" -vv
```

The fork tests run against the real lenders and pools on a local copy of mainnet; nothing is sent anywhere.

| Test file | What it covers |
|---|---|
| `test/Executor.t.sol` | 20 unit and fuzz tests: profit to owner with each lender, `minProfit`, losing routes revert, pause rules, allowlists, plan expiry, malformed routes, callbacks refusing strangers and foreign loans, owner functions, a USDT-style token |
| `test/Fork.t.sol` | Real Morpho, Balancer and Aave flash loans, V2 and V3 swaps, gas per lender |
| `test/OwnerRehearsal.t.sol` | Key scenarios: stolen executor key, kill switch, two-step ownership move, rescue, strangers |

## How to report

Open an issue on the repository, or reply wherever you found this request. If you find something exploitable,
please say so privately first, although nothing will be deployed until findings are resolved.

## Licence

MIT (see `LICENSE`). You are free to build, run, quote and reuse the code, including in your findings.

## What is at stake

The pilot risks about 0.035 ETH: the executor's gas float and the deployment cost. The contract never holds funds.
We ask for a review anyway because the same contract would carry more if the pilot succeeds.
