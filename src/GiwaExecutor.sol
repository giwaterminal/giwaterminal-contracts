// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title GIWA Terminal — 24/7 order executor (no owner, no state between transactions, no permissions)
/// @notice Created by GiwaDelegate in its constructor (`delegate` = that GiwaDelegate) and callable ONLY by a wallet
///         delegated (EIP-7702) to that GiwaDelegate, i.e. a terminal wallet during `executeOrder`.
///         The wallet transfers it ONLY the order amount (ETH on a buy, tokens on a sell); the executor runs the steps
///         the keeper built (approve + sell, a buy on a curve, two legs ETH → quote → token…) and at the end returns to
///         the calling wallet (msg.sender) EVERYTHING it holds: ETH, the order's token and the `extra` tokens.
///         The wallet measures what it received and what it lost on its own balances: the executor needs no trust.
/// @dev    Security:
///         - it has no permission over the wallet (the wallet never approves it; it only transfers amountIn) nor over
///           anyone: nobody should approve tokens to it (whatever is approved can be spent by any order of any keeper);
///         - no storage: nothing is kept between transactions (lock in transient storage);
///         - `run` is only callable by an account whose code is the 7702 designation `0xef0100 || delegate`
///           (EXTCODEHASH). So while the wallet transfers the tokens (window between `transfer` and `run`), a token hook
///           or a third party can't call `run` to take what is there: only another Giwa wallet could, and none can be
///           forced to (execute = only itself, executeOrder = only a keeper, with its owner's signature). Also (audit
///           A-2) the wallet must be INSIDE its own executeOrder (`inOrder()`): anyone can delegate their EOA to the
///           public GiwaDelegate, and without this they could use the executor at will (approvals, per-address caps…);
///         - (audit A-1) `run` returns what the wallet received FROM THE EXECUTOR (tokenBack, ethBack) and the wallet
///           counts only that: the route's output has to reach the executor (to = executor), not the wallet directly;
///         - everything left at the end goes to msg.sender (there is no selectable `recipient`: the keeper's steps can
///           never send funds elsewhere);
///         - residual approvals: every step that is `approve(spender, x)` is reset to 0 at the end (so a malicious
///           launchpad is not left allowed to spend what the executor holds in a future order of another wallet);
///         - a step can't target the executor itself nor the calling wallet;
///         - it receives ETH from anyone (empty receive: 2300 gas is enough for WETH.withdraw or curve `transfer`s).
///         Steps with `patch` (taxed tokens, amounts only known at execution): before the call it writes into `data`
///         (at byte `offset`) the executor's CURRENT balance of `asset` (address(0) = ETH).
///         `value == type(uint256).max` sends all the executor's ETH.
///           patch = (uint256(uint160(asset)) << 32) | (offset + 1)   · 0 = no patch · offset ≥ 4 and offset + 32 ≤ data.length
contract GiwaExecutor {
    /// @notice 1.1: `wallet()` tells which wallet the current `run` belongs to (GiwaRouter charges that wallet's fee profile).
    string public constant VERSION = "1.1.0";
    /// @dev keccak256("giwa.executor.lock") - 1 (transient storage, EIP-1153)
    bytes32 private constant LOCK = 0x04bb3fd942d115f36a8360ddd55e96e320ac6e0a5bf8475d1b2c23900b6570be;
    /// @dev keccak256("giwa.executor.wallet") - 1 (transient storage): the wallet of the current run (0 outside a run)
    bytes32 private constant WALLET = 0xbdb58eed58e29cf25c31e28bc209061ae8e5798f9a17650c9f872dbb7e6368d1;

    /// @notice The GiwaDelegate that created it: only wallets delegated to it can call `run`.
    address public immutable delegate;
    /// @notice keccak256(0xef0100 || delegate): EXTCODEHASH of a wallet delegated (EIP-7702) to `delegate`.
    bytes32 public immutable walletCodeHash;

    struct Step { address to; uint256 value; bytes data; uint256 patch; }

    constructor() {
        delegate = msg.sender;
        walletCodeHash = keccak256(abi.encodePacked(hex"ef0100", msg.sender));
    }

    receive() external payable {}

    /// @param steps the steps built by the keeper (the same operation the web would do, but from the executor)
    /// @param token the order's token (returned in full to the wallet at the end)
    /// @param extra other tokens to return in full (e.g. the intermediate quote of a two-leg route)
    /// @return tokenBack how much the wallet's `token` balance ROSE while the executor returned it (tax included)
    /// @return ethBack   the ETH the executor returned to the wallet
    /// @dev    [audit A-1] the wallet counts ONLY this as received: income reaching the wallet by another path during
    ///         the steps (an airdrop or vesting anyone can claim, a refund of an expired deposit) does not pay the order.
    ///         [audit A-2] only during an executeOrder of that wallet (inOrder), not whenever any delegated EOA wants.
    function run(Step[] calldata steps, address token, address[] calldata extra) external payable returns (uint256 tokenBack, uint256 ethBack) {
        require(msg.sender.codehash == walletCodeHash, "only giwa wallet");
        require(IGiwaWalletE(msg.sender).inOrder(), "no order");
        uint256 lock;
        assembly { lock := tload(LOCK) }
        require(lock == 0, "reentrant");
        assembly { tstore(LOCK, 1) }
        assembly { tstore(WALLET, caller()) }
        // [audit A-2] the spender is read AFTER the patch (it used to be read from the original calldata: a patch over
        // the spender left a persistent approval to another address); increaseAllowance is reset too
        address[] memory apTok = new address[](steps.length);
        address[] memory apSp = new address[](steps.length);
        for (uint256 i; i < steps.length; i++) {
            Step calldata s = steps[i];
            require(s.to != address(this) && s.to != msg.sender, "bad step");
            uint256 v = s.value == type(uint256).max ? address(this).balance : s.value;
            bytes memory d = s.data;
            if (s.patch != 0) {
                uint256 off = uint32(s.patch) - 1;
                require(off >= 4 && off + 32 <= d.length, "bad patch");
                address a = address(uint160(s.patch >> 32));
                uint256 bal = a == address(0) ? address(this).balance : _bal(a);
                assembly { mstore(add(add(d, 32), off), bal) }
            }
            if (d.length >= 68 && (bytes4(d) == 0x095ea7b3 || bytes4(d) == 0x39509351)) {
                uint256 sp;
                assembly { sp := mload(add(d, 36)) }
                apTok[i] = s.to; apSp[i] = address(uint160(sp));
            }
            (bool ok, bytes memory r) = s.to.call{value: v}(d);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
        // residual approvals back to 0 (approve(spender, 0)); if the token rejects it, it doesn't matter (no revert)
        for (uint256 i; i < steps.length; i++) {
            if (apTok[i] == address(0)) continue;
            (bool ok, ) = apTok[i].call(abi.encodeWithSelector(0x095ea7b3, apSp[i], uint256(0)));
            ok;
        }
        tokenBack = _giveBack(token);
        for (uint256 i; i < extra.length; i++) _giveBack(extra[i]);
        ethBack = address(this).balance;
        if (ethBack > 0) {
            (bool ok, ) = msg.sender.call{value: ethBack}("");
            require(ok, "eth back");
        }
        assembly { tstore(LOCK, 0) }
        assembly { tstore(WALLET, 0) }
    }

    /// @notice [1.1] The wallet whose order is running now (address(0) outside `run`). Read by GiwaRouter, only for executors
    ///         registered in GiwaKeepers, to charge the wallet's own fee profile (discount, referral share, cashback).
    function wallet() external view returns (address w) { assembly { w := tload(WALLET) } }

    function _bal(address t) private view returns (uint256 b) {
        (bool ok, bytes memory r) = t.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        require(ok && r.length >= 32, "balanceOf");
        b = abi.decode(r, (uint256));
    }

    /// @dev returns how much the wallet's balance of `t` ROSE with this transfer (what really arrived, tax included)
    function _giveBack(address t) private returns (uint256 arrived) {
        if (t == address(0)) return 0;
        uint256 b = _bal(t);
        if (b == 0) return 0;
        uint256 w0 = _balOf(t, msg.sender);
        (bool ok, bytes memory r) = t.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, b));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "token back");
        uint256 w1 = _balOf(t, msg.sender);
        arrived = w1 > w0 ? w1 - w0 : 0;
    }

    function _balOf(address t, address who) private view returns (uint256 b) {
        (bool ok, bytes memory r) = t.staticcall(abi.encodeWithSelector(0x70a08231, who));
        require(ok && r.length >= 32, "balanceOf");
        b = abi.decode(r, (uint256));
    }
}

/// @dev the wallet (GiwaDelegate code) tells whether it is inside its own executeOrder (transient lock set)
interface IGiwaWalletE { function inOrder() external view returns (bool); }
