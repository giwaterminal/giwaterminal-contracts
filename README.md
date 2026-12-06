# GiwaTerminal Contracts

Smart contracts used by [GiwaTerminal](https://giwaterminal.com), a real-time trading terminal on GIWA.

The sources in this repository are exactly the ones deployed and verified on GIWA Sepolia (chain id 91342). Compiling them with the settings below produces bytecode identical, byte for byte (metadata hash included), to the code at each address.

The next release (fixes and the full test suite) is on the [`next`](https://github.com/giwaterminal/giwaterminal-contracts/tree/next) branch.

## Deployed contracts (GIWA Sepolia)

| Contract | Address | Source |
|---|---|---|
| GiwaRouter | [0xAa72ff0d454d16f522Ef56f3cB082a1A97fe4cA6](https://sepolia-explorer.giwa.io/address/0xAa72ff0d454d16f522Ef56f3cB082a1A97fe4cA6) | `src/GiwaRouter.sol` |
| GiwaV4Router | [0x11fD6FdD72B075D771DEF4bECa086d62e1593909](https://sepolia-explorer.giwa.io/address/0x11fD6FdD72B075D771DEF4bECa086d62e1593909) | `src/GiwaV4Router.sol` |
| GiwaDelegate | [0xb2Cb87Af22D8dE86d9ceC955Cd6B128003b03C8F](https://sepolia-explorer.giwa.io/address/0xb2Cb87Af22D8dE86d9ceC955Cd6B128003b03C8F) | `src/GiwaDelegate.sol` |
| GiwaExecutor | [0xAa66260D68e960ae3F833Df087d235fAB33A1ec6](https://sepolia-explorer.giwa.io/address/0xAa66260D68e960ae3F833Df087d235fAB33A1ec6) | `src/GiwaExecutor.sol` |
| GiwaKeepers | [0x90cfc4b06077A600C7613B2Bc8E01A4B48507999](https://sepolia-explorer.giwa.io/address/0x90cfc4b06077A600C7613B2Bc8E01A4B48507999) | `src/GiwaKeepers.sol` |
| GiwaRefVault | [0x4120ECbfb2f790356aFE70cf226ee25E255463ED](https://sepolia-explorer.giwa.io/address/0x4120ECbfb2f790356aFE70cf226ee25E255463ED) | `vault/src/GiwaRefVault.sol` |

GiwaRefVault was deployed earlier than the rest, so it lives in its own Foundry project (`vault/`) with the `GiwaOwned.sol` version it was compiled with.

## What each contract does

- **GiwaRouter**: swaps on Uniswap V2/V3-style pools of any launchpad, including routes through other quote tokens (ETH → quote → token).
- **GiwaV4Router**: swaps on Uniswap V4 pools. No owner, no fee, holds no funds.
- **GiwaDelegate**: EIP-7702 delegate code for user wallets. Executes trades and signed 24/7 orders (limit, take-profit, stop-loss) and charges the terminal fee in the same transaction.
- **GiwaExecutor**: created by GiwaDelegate; runs order calls in isolation.
- **GiwaKeepers**: registry of the keepers allowed to trigger signed orders, plus fee configuration.
- **GiwaRefVault**: holds referral rewards until each referrer claims them.
- **GiwaOwned**: two-step ownership with a guardian that can only de-escalate.

## Build

Requires [Foundry](https://getfoundry.sh).

```sh
forge build
cd vault && forge build
```

Compiler settings (same as verified): solc 0.8.26, optimizer on, 200 runs, EVM version cancun, viaIR off, metadata bytecodeHash ipfs.

## License

MIT (see the SPDX header of each source file).
