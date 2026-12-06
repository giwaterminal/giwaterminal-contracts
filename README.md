# GiwaTerminal Contracts

Smart contracts used by [GiwaTerminal](https://giwaterminal.com), a real-time trading terminal on GIWA.

The sources in this repository are exactly the ones deployed and verified on GIWA Sepolia (chain id 91342). Compiling them with the settings below produces bytecode identical, byte for byte (metadata hash included), to the code at each address.

## Deployed contracts (GIWA Sepolia)

| Contract | Version | Address | Source |
|---|---|---|---|
| GiwaRouter | 3.2.0 | [0xaA64e272f044C54cD931Eb727b85bd27e748937B](https://sepolia-explorer.giwa.io/address/0xaA64e272f044C54cD931Eb727b85bd27e748937B) | `src/GiwaRouter.sol` |
| GiwaV4Router | 1.1.0 | [0x11fD6FdD72B075D771DEF4bECa086d62e1593909](https://sepolia-explorer.giwa.io/address/0x11fD6FdD72B075D771DEF4bECa086d62e1593909) | `src/GiwaV4Router.sol` |
| GiwaDelegate | 3.3.0 | [0xd8B90f2c48082fc9a60bD353e42A8D200699E0C7](https://sepolia-explorer.giwa.io/address/0xd8B90f2c48082fc9a60bD353e42A8D200699E0C7) | `src/GiwaDelegate.sol` |
| GiwaExecutor | 1.1.0 | [0x0cAC6407f6d661680Da2CE4dBF1A733BAaddF9E1](https://sepolia-explorer.giwa.io/address/0x0cAC6407f6d661680Da2CE4dBF1A733BAaddF9E1) | `src/GiwaExecutor.sol` |
| GiwaKeepers | 2.1.0 | [0x5C588a57e6836a8665e35963C5a212b30E4AB617](https://sepolia-explorer.giwa.io/address/0x5C588a57e6836a8665e35963C5a212b30E4AB617) | `src/GiwaKeepers.sol` |
| GiwaRefVault | 2.0.0 | [0x4120ECbfb2f790356aFE70cf226ee25E255463ED](https://sepolia-explorer.giwa.io/address/0x4120ECbfb2f790356aFE70cf226ee25E255463ED) | `vault/src/GiwaRefVault.sol` |

GiwaRefVault holds the referrers' balances and was not redeployed, so its deployed source lives in its own Foundry project (`vault/`) with the `GiwaOwned.sol` version it was compiled with. `src/GiwaRefVault.sol` is the same code with English names and comments, used by the tests.

## What each contract does

- **GiwaRouter**: swaps on Uniswap V2/V3-style pools of any launchpad, 1 to 4 hops, with the platform fee (at most 1 %) charged on-chain. A 24/7 order run by a registered executor pays the wallet's own fee profile.
- **GiwaV4Router**: swaps on Uniswap V4 pools of any PoolManager. No owner, no fee, holds no funds.
- **GiwaDelegate**: EIP-7702 delegate code for user wallets. Batched `execute` with the fee measured on the wallet's own balances, and signed 24/7 orders (limit, take-profit, stop-loss) executed by registered keepers within what the owner signed.
- **GiwaExecutor**: created by GiwaDelegate; runs a 24/7 order's steps with only the order amount and returns everything to the wallet.
- **GiwaKeepers**: keeper registry, executor registry and fee settings (fee capped at 1 %, per-wallet discount, referral share and cashback). The treasury can never be a keeper.
- **GiwaRefVault**: holds referral rewards until each referrer claims them.
- **GiwaOwned**: two-step ownership with a guardian that can only de-escalate.

## Build and test

Requires [Foundry](https://getfoundry.sh).

```sh
git clone --recurse-submodules https://github.com/giwaterminal/giwaterminal-contracts
cd giwaterminal-contracts
forge test
cd vault && forge build
```

Compiler settings (same as verified): solc 0.8.26, optimizer on, 200 runs, EVM version cancun, viaIR off, metadata bytecodeHash ipfs. Sources are checked out with LF line endings (`.gitattributes`), as the metadata hash depends on them.

## License

MIT (see the SPDX header of each source file).
