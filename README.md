# GiwaTerminal Contracts (next)

Smart contracts used by [GiwaTerminal](https://giwaterminal.com), a real-time trading terminal on GIWA.

**This `next` branch holds the next release; it is not deployed yet.** The `main` branch holds exactly what is deployed and verified on GIWA Sepolia (chain id 91342), byte for byte.

## What changes from the deployed version

| Contract | Deployed | Next | Change |
|---|---|---|---|
| GiwaKeepers | 2.0.0 | 2.1.0 | Executor registry; the treasury can never be a keeper (either way round); a cashback address that became the treasury earns no cashback |
| GiwaExecutor | 1.0.0 | 1.1.0 | `wallet()`: the wallet whose 24/7 order is running (transient storage, zero outside `run`) |
| GiwaRouter | 3.1.0 | 3.2.0 | A 24/7 order called by a registered executor pays the wallet's own fee profile (discount, referral share, cashback); no cashback to a referrer of the same trade |
| GiwaDelegate | 3.2.0 | 3.3.0 | No cashback to a referrer of the same trade, so a route-fee order no longer reverts when the wallet's cashback address is one of its referrers. Same EIP-712 domain and nonce slot as 3.x |
| GiwaV4Router | 1.1.0 | 1.1.0 | Unchanged |
| GiwaRefVault | 2.0.0 | 2.0.0 | Unchanged and not redeployed (it holds the referrers' balances). `src/GiwaRefVault.sol` is the same code with English names and comments, used by the tests; the deployed source is in `main` |

## Contracts

- **GiwaRouter**: swaps on Uniswap V2/V3-style pools of any launchpad, 1 to 4 hops, with the platform fee (at most 1 %) charged on-chain.
- **GiwaV4Router**: swaps on Uniswap V4 pools of any PoolManager. No owner, no fee, holds no funds.
- **GiwaDelegate**: EIP-7702 delegate code for user wallets. Batched `execute` with the fee measured on the wallet's own balances, and signed 24/7 orders (limit, take-profit, stop-loss) executed by registered keepers within what the owner signed.
- **GiwaExecutor**: created by GiwaDelegate; runs a 24/7 order's steps with only the order amount and returns everything to the wallet.
- **GiwaKeepers**: keeper registry, executor registry and fee settings (fee capped at 1 %, per-wallet discount, referral share and cashback).
- **GiwaRefVault**: holds referral rewards until each referrer claims them.
- **GiwaOwned**: two-step ownership with a guardian that can only de-escalate.

## Build and test

Requires [Foundry](https://getfoundry.sh).

```sh
git clone --recurse-submodules -b next https://github.com/giwaterminal/giwaterminal-contracts
forge test
```

Compiler settings: solc 0.8.26, optimizer on, 200 runs, EVM version cancun, viaIR off.

## License

MIT (see the SPDX header of each source file).
