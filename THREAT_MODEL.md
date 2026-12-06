# Threat model: the Executor contract

What can go wrong with `contracts/src/Executor.sol`, what stops it, and which test proves it. Phase 1 is
contract-only: no deployment, no keys, no transactions. Everything runs in local tests and on a local fork.

## What the contract is

One function, `execute(plan)`, borrows a token with a flash loan, swaps it round a closed route of up to four
Uniswap V2 or V3 pools, repays the loan and sends whatever is left over to the owner, all in one transaction.
If any step fails, or what is left over is less than `minProfit`, the whole transaction reverts and nothing changes,
except that the sender pays gas for the reverted attempt.

## Roles

| Role | Who | Can | Cannot |
|---|---|---|---|
| **Owner** | Cold wallet (offline phone for the pilot; hardware wallet or a Safe once amounts grow) | Change the executor, the allowlists, pause and unpause, transfer ownership (two-step), rescue stray tokens (to itself only) | Trade (it is not the executor, so its key never needs to be online) |
| **Executor** | Hot key on the engine machine, holding gas only | Call `execute`; pause | Unpause, change settings, withdraw, choose where profit goes |
| **Lenders** | Morpho Blue, Balancer V2 Vault, Aave V3 Pool (fixed at deployment) | Call their own callback, only during our `execute` | Anything else |
| **Anyone else** | | Nothing that changes state | |

## Threats

| # | Threat | Defence | Test |
|---|---|---|---|
| 1 | Someone other than the engine starts trades (to waste gas, or to trade at a bad moment) | `execute` requires `msg.sender == executor` | `test_only_executor_can_trade` |
| 2 | The hot key is stolen | It can only call `execute` (which must be profitable and only pays the owner) and pause. It cannot withdraw or redirect profit. The owner replaces it with `setExecutor` | `test_owner_functions`, `test_pause_rules` |
| 3 | Funds sit in the contract and get stolen | The contract holds nothing between transactions; profit goes to the owner in the same transaction; `rescue` pays only the owner | `test_profit_goes_to_owner_with_each_provider`, fuzz |
| 4 | A trade loses money | Final balance must be ≥ starting balance + `minProfit`, after repaying the loan, or everything reverts | `test_min_profit_is_enforced`, `test_losing_route_reverts_and_changes_nothing`, fuzz |
| 5 | A fake lender calls the callback | Each callback checks `msg.sender` is the lender fixed at deployment | `test_callbacks_refuse_strangers` |
| 6 | A real lender is used to call us with someone else's data. The Balancer Vault lets **anyone** name any recipient; Aave's pool passes through whoever started the loan | Callbacks run only while our own `execute` is in progress (`ACTIVE`) and only with the exact plan it sent (hash match). Aave's `initiator` must be this contract | `test_someone_elses_balancer_loan_to_us_is_refused`, `test_someone_elses_aave_loan_to_us_is_refused`, `test_provider_calling_back_outside_execute_is_refused` |
| 7 | A fake V3 pool asks to be paid | `uniswapV3SwapCallback` accepts only the pool being swapped at that moment, and only during the swap | `test_callbacks_refuse_strangers` |
| 8 | Re-entering `execute` during a trade | The `IDLE`/`ACTIVE` state guard | Covered by the state check; the callbacks cannot reach `execute` (only the executor key can) |
| 9 | Routing through a malicious pool or token (fake pools can lie about reserves or steal approvals) | Owner-set allowlists of pools and start tokens; the route must start and end in the start token and each hop must take the token held | `test_allowlists`, `test_bad_routes` |
| 10 | A delayed transaction lands on a stale price | `maxBlock`: the plan expires | `test_plan_expires` |
| 11 | A V3 pool runs out of liquidity mid-swap and takes only part of the input | Revert with `PartialFill` unless the whole input was taken | `test_v3_partial_fill_reverts` |
| 12 | Tokens with odd behaviour: no return value (USDT), refusing non-zero to non-zero approvals | Low-level calls that accept no return data; approvals reset to 0 first | `test_usdt_style_token` |
| 13 | Lender fees change | The profit check is on the real balance after repayment, so any fee is included automatically; fork tests read today's fees | `test_balancer_fee_is_paid_when_set`, `test_fork_lender_fees` |
| 14 | Ownership handed to a wrong address | Two-step transfer: nothing changes until the new owner accepts | `test_owner_functions` |
| 15 | Emergency | Executor or owner can pause; only the owner (cold) can unpause | `test_pause_rules` |

## Static-analysis notes (forge lint)

- **"external call can be reentered before `_state` is updated"**: this is intended. The lender must call back into
  the contract while `_state` is `ACTIVE`; that is how a flash loan works. Re-entry is controlled by the callback
  checks (threats 5–8), and `execute` itself cannot be re-entered because only the executor key can call it.
- **"event emitted after an external call"**: `Executed` is emitted after the profit transfer, the last step.
  The engine should read the token transfer as the source of truth.
- **"typecast can truncate"**: `int256(amountIn)` in the V3 swap. The borrowed amount is capped at
  `type(int256).max`, and every later hop's input is the output of a real pool.
- **"missing zero-address check"**: `setExecutor(0)` is allowed on purpose, as a way to disable trading.
  `transferOwnership(0)` just cancels a pending transfer.

## What the contract does **not** protect against

These are risks the engine, the submission method and the operator must handle. They are not bugs in the contract.

- **Being front-run or sandwiched.** A public mempool transaction showing a profitable route can be copied. The
  defence is private submission (Flashbots bundles on Ethereum) and tight `maxBlock` and `minProfit` values. On
  Base there is no public mempool, but there is ordering competition.
- **Gas spent on reverts.** A failed trade costs gas, which is the main way this strategy loses money. Bundles that
  revert are not included on Ethereum; on Base, every revert is paid for.
- **Wrong maths in the engine.** The contract enforces "profit ≥ minProfit", not "this was the best trade".
- **A compromised owner key.** It controls everything. Use an offline device: for the pilot, an offline phone (AirGap Vault); a hardware wallet, and later a Safe, once amounts grow.
- **Bugs in the lenders or pools themselves.** Only allowlist well-established contracts.
- **Gas price.** `minProfit` is in tokens, gas is in ETH. The engine must set `minProfit` to cover gas, and must not
  send the transaction when it would not.

## Before any deployment (later phases)

1. Fork replay of recorded opportunities (Phase 2), measuring gas and output against the research platform's
   predictions.
2. An independent review of this contract.
3. Deploy with the cold wallet on Base, with small allowlists, and pause it until the engine is ready.
