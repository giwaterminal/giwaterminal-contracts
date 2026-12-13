# GiwaTerminal Contracts

Smart contracts used by [GiwaTerminal](https://giwaterminal.com), a real-time trading terminal on GIWA.

## Contracts

| Contract | Role |
|---|---|
| `GiwaRouter` | Swaps on Uniswap V2/V3-style pools of any launchpad, 1 to 4 hops, with the platform fee (at most 1 %) charged on-chain |
| `GiwaV4Router` | Swaps on Uniswap V4 pools of any PoolManager. No owner, no fee, holds no funds |
| `GiwaDelegate` | EIP-7702 code for user wallets: batched `execute` and signed 24/7 orders run by registered keepers |
| `GiwaExecutor` | Created by `GiwaDelegate`; runs a 24/7 order's steps holding only the order amount, then returns everything |
| `GiwaKeepers` | Keeper and executor registry, fee settings (capped at 1 %) and per-wallet fee profiles |
| `GiwaRefVault` | Holds referral and cashback credits until each account claims them |
| `GiwaOwned` | Two-step ownership plus a guardian that can only de-escalate |
| `lib/GiwaMath` | 512-bit `mulDiv` |
| `lib/GiwaApprovals` | Recognises permission-granting calls (approve, increaseAllowance, setApprovalForAll, Permit2) and builds their revocation |

## Architecture

```
user wallet (EOA) ──EIP-7702──> GiwaDelegate code
   │  execute(calls)            batched calls signed by the wallet itself; fee measured on the wallet's balances
   │  executeOrder(order, sig)  keeper-triggered; amountIn moved to GiwaExecutor, result measured on the wallet
   │  executeOrderDirect(...)   keeper-triggered; the wallet makes exactly the calls its key signed
   │
   ├──> GiwaExecutor      created by GiwaDelegate; runs the keeper's steps with only the order amount, returns everything
   ├──> GiwaKeepers       keeper / executor registry, fee settings and per-wallet fee profiles (fee ≤ 1 %)
   ├──> GiwaRefVault      referral and cashback credits, claimed by each account
   └──> GiwaRouter / GiwaV4Router / launchpad curves   the markets
```

Deployment order: `GiwaRefVault` → `GiwaKeepers` → `GiwaRouter` → `GiwaDelegate` (its constructor creates `GiwaExecutor`) → `GiwaV4Router`, then the owner registers the executor with `GiwaKeepers.setExecutor(executor, true)`. `GiwaRouter` and `GiwaDelegate` hold the `GiwaKeepers` and `GiwaRefVault` addresses as immutables, so the contracts are deployed together as one set.

### Orders

- **`executeOrder`**: the wallet transfers only `amountIn` to `GiwaExecutor`, which runs the keeper's steps and returns everything it holds. The wallet then checks, on its own balances, the signed minimum output, that nothing else was lost, the fee and the keeper's gas (at most the signed `maxGas`).
- **`executeOrderDirect`**: the wallet signs the exact calls it will make (for tokens that can't leave the holder before graduating, or any route known when signing). The keeper only chooses when.
- **Kinds**: 0 limit buy, 1 buy on the way up, 2 take profit, 3 stop loss. Anything else, or a kind on the wrong side, is refused.
- **Signatures**: EIP-712, domain `("GiwaDelegate", "1", chainId, verifyingContract = the wallet)`. Each nonce works once; the wallet can cancel one nonce, a bitmap word, or every nonce below a floor (`cancelOrdersBelow`). Nonces live in the ERC-7201 namespace `giwa.delegate.orders`.
- **Lifetime**: an order's `deadline` may be at most 30 days ahead of its execution.

### Fees

- Platform fee: 1 % (0.9 % with a referrer) by default, set in `GiwaKeepers` and never above 1 %. Fees are rounded down.
- Referral share: by default 28 % of the fee (25 % level 1, 3 % level 2), credited in `GiwaRefVault`. The 25 : 3 split is fixed; the size of the share is a per-wallet setting (0 to 100 % of the fee).
- Cashback: an optional per-wallet share of the fee, credited to an address only the wallet itself can choose.
- `GiwaV4Router` charges nothing; when the terminal uses it, the wallet's `execute` charges the fee around the call.

## Roles and trust model

| Role | Can | Can't |
|---|---|---|
| Owner of `GiwaKeepers` and `GiwaRefVault` | Add / remove keepers and executors; move the treasury; set the fee (≤ 1 %, fee with referrer ≤ fee); appoint the fee manager and the guardian; vault: minimum claim (≤ 0.01 ETH), turn emergency mode off, sweep ETH that belongs to nobody | Raise the fee above 1 %; move any wallet's funds or any credited vault balance |
| Guardian | Remove a keeper, an executor or the fee manager; turn the vault's emergency mode on (claims with no minimum); step down | Anything that adds power or moves funds |
| Fee manager (optional) | Per-wallet discount, referral share and cashback share | Raise anyone's fee; choose cashback destinations |
| Keeper | Execute orders a wallet signed, choosing when, the route (`executeOrder`) and its gas (≤ signed `maxGas`) | Change any signed field or the referrers, take funds beyond the signed gas, execute below `minPrice` |
| Treasury | Receive the platform fee | Be a keeper or an executor |

- Every privileged change emits an event.
- Ownership changes are two-step (`transferOwnership` + `acceptOwnership`); there is no `renounceOwnership`.
- `GiwaRouter`, `GiwaV4Router`, `GiwaDelegate` and `GiwaExecutor` have no owner.
- Nobody, the owner included, can move a wallet's funds or a credited vault balance.
- On a production network the owner is meant to be a timelock controlled by a multisig, and the guardian a separate multisig.

## Assumptions and accepted risks

1. **Centralization**: keepers, executors, the treasury and fee profiles are managed by the owner and the fee manager. A compromised owner could lower fees, redirect the *future* treasury share or register a malicious keeper or executor; it can never touch wallet funds or credited vault balances, nor charge more than 1 %. Mitigation: timelock and multisig ownership, guardian de-escalation.
2. **Registered executors are trusted to report their wallet**: `GiwaRouter` applies the fee profile of the wallet a registered `GiwaExecutor` reports as running. Only the owner registers executors; the guardian can remove one at once.
3. **Keeper discretion within the signature**: there is no on-chain oracle. Kinds 0 and 2 fire when the keeper decides; the user's protection is `minPrice`, enforced on every order. Kinds 1 and 3 are also bounded by the signed trigger with a 5 % tolerance (`TRIGGER_TOL_BPS`) that absorbs the execution's own price impact and fee, so a stop loss may execute up to 5 % above the trigger.
4. **Routes are chosen by the keeper** in `executeOrder`: any call can run inside `GiwaExecutor`, which only ever holds the order amount. The wallet checks the outcome on its own balances.
5. **Referral payouts with `feeInRoute`**: the signed referrers must be paid by the route. If the router skips them (vault payment failed, `RefSkipped`), the order reverts and can be executed without `feeInRoute`, where the wallet pays them itself.
6. **Re-delegation**: if a wallet delegates to other code that writes to the `giwa.delegate.orders` namespace and later comes back, cancellations could be lost. Before re-delegating away, wallets should raise the floor with `cancelOrdersBelow`. Any code signing orders under the same EIP-712 domain must keep the same storage layout.
7. **Rounding**: fees are rounded down; a small enough trade can pay 0 fee. Nobody is charged more than the configured rate.
8. **Output measurement**: the routers measure `out` as the recipient's balance increase (`to.balance` for ETH). A recipient that forwards ETH on receipt reads a lower increase, so the swap reverts on `minOut`; it can never read higher.
9. **Permission revocation is best effort**: approvals granted during an order are revoked with an unchecked call, so a token that rejects `approve(spender, 0)` does not undo an otherwise valid order. The wallet never approves `GiwaExecutor`, and the executor holds no funds between transactions.
10. **Quotes are not `view`**: `quote` / `quoteSwap` run the real swap and revert with the result; call them with `eth_call`.
11. **The treasury must accept ETH**: if it rejects ETH, every trade with a fee reverts until the owner moves it.
12. **Vault minimum**: `minClaim` (≤ 0.01 ETH) applies to `claim` and relayed `claimTo`; `withdrawTo` ignores it, so no balance can be frozen by raising it.
13. **Wrappers**: `isWrapper` in `GiwaRouter` is written once in the constructor and has no setter by design.
14. **V4 PoolManagers and hooks** are chosen by whoever builds the route; `GiwaV4Router` only trusts the PoolManager it unlocked in the same call.

## Deployments

All contracts are verified on the GIWA Sepolia explorer.

| Contract | GIWA Sepolia (chain id 91342) |
|---|---|
| GiwaRefVault | [`0x5ced47DC0C6ED6aA4C52D5Ec8e0084DBfB0e910c`](https://sepolia-explorer.giwa.io/address/0x5ced47DC0C6ED6aA4C52D5Ec8e0084DBfB0e910c) |
| GiwaKeepers | [`0x3939A7F4CE01d35f5567363E6fC555EecDEa5312`](https://sepolia-explorer.giwa.io/address/0x3939A7F4CE01d35f5567363E6fC555EecDEa5312) |
| GiwaRouter | [`0xdaBD3B4E71Af7F67eAD7c656B0b0E5f38D31188A`](https://sepolia-explorer.giwa.io/address/0xdaBD3B4E71Af7F67eAD7c656B0b0E5f38D31188A) |
| GiwaDelegate | [`0x9d7442BC555E8d147F35479F581959F98D535Cb6`](https://sepolia-explorer.giwa.io/address/0x9d7442BC555E8d147F35479F581959F98D535Cb6) |
| GiwaExecutor | [`0x56AF8AbF8be17197cD081f45e14E850EA62b8a91`](https://sepolia-explorer.giwa.io/address/0x56AF8AbF8be17197cD081f45e14E850EA62b8a91) |
| GiwaV4Router | [`0x0bB87fe743826542e75E78E356d3c6AFD07e98D7`](https://sepolia-explorer.giwa.io/address/0x0bB87fe743826542e75E78E356d3c6AFD07e98D7) |

| Role | Address |
|---|---|
| Owner | `0x62F6A54E00145678B493Ef561783a9d63d9b11B4` |
| Guardian | `0x77b0f4a0e5f395b8d0a8748326BdE27B6b00AE75` |
| Keeper | `0xe84B00Ef95Bb14703bdA1c6d59b280EdBE4E1FC9` |
| Treasury | `0xA55b86d52bcf17E8D5621324E1fE0DFd3A5B5DFF` |

Explorer: <https://sepolia-explorer.giwa.io>

## Build and test

Requires [Foundry](https://getfoundry.sh).

```sh
git clone --recurse-submodules https://github.com/giwaterminal/giwaterminal-contracts
cd giwaterminal-contracts
forge build
forge test
```

The test suite runs without a fork (EIP-7702 is simulated with Foundry's `signAndAttachDelegation`).

Compiler settings: solc 0.8.26, optimizer on, 200 runs, EVM version cancun, viaIR off, metadata bytecodeHash ipfs. Sources are checked out with LF line endings (`.gitattributes`), as the metadata hash depends on them.

## License

MIT (see the SPDX header of each source file).
