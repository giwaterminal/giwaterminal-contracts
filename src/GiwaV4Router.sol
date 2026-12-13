// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title GIWA — generic Uniswap V4 router
/// @notice One contract to trade V4 pools of ANY PoolManager (each launchpad's own, with its hook): the PoolManager
///         and each hop's PoolKey come in the call. Exact-in, 1 to 4 hops inside the same PoolManager, native ETH or
///         ERC-20 in and out.
///         No owner, no fee, no state: it holds no funds between calls. The terminal's 1% is charged by its delegate
///         (EIP-7702) around the call; the bot uses it with no fee.
/// @dev Security:
///      · unlockCallback only accepts the PoolManager THIS call unlocked (transient storage), never another one.
///      · and only with the SAME data the router passed to unlock() (keccak256 in transient storage), once per
///        swap / quote: an illegitimate PoolManager can't change the route, token, amount or recipient.
///      · The payer is always swap()'s msg.sender: nobody can spend someone else's approval.
///      · `spent` is what unlockCallback itself settled with the PoolManager, recorded in transient storage by
///        this contract; the value returned by unlock() is not trusted.
///      · minOut is measured as the balance increase of `to` (taxed tokens included). For ETH out that is to.balance:
///        if `to` is a contract that forwards ETH on receipt, its increase can read lower and the swap reverts on
///        minOut (never the other way round).
///      · Partial fill (price limit) only on the first hop; unused ETH goes back to msg.sender.
///      · Which PoolManagers / hooks are trusted is decided by whoever builds the route (fixed list in the web and bot).
///      · quote(): runs the real swap inside unlock and reverts with the result (use with eth_call). Includes the
///        hook's fees. It can't be `view` (unlock and the swap write state before the revert undoes it).
///      · Reentrancy: one swap or quote at a time (T_PM in transient storage, checked by _check), and the callback
///        is single use per unlock (T_DATA).
contract GiwaV4Router {
    /// @dev V4 = Uniswap v4 (the protocol)
    struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }
    struct Hop { PoolKey key; bool zeroForOne; bytes hookData; }
    struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }

    uint160 private constant MIN_SQRT = 4295128739 + 1;
    uint160 private constant MAX_SQRT = 1461446703485210103287273052203988822378723970342 - 1;

    /// @dev transient slot: the PoolManager unlocked in this call (0 = none)
    uint256 private constant T_PM = 1;
    /// @dev transient slot: who pays the input (swap's msg.sender)
    uint256 private constant T_PAYER = 2;
    /// @dev transient slot: keccak256 of the data passed to unlock (0 = none / already used)
    uint256 private constant T_DATA = 3;
    /// @dev transient slot: the input the callback settled with the PoolManager in this swap
    uint256 private constant T_SPENT = 4;

    error Quoted(uint256 amountIn, uint256 amountOut);

    event Swapped(address indexed sender, address indexed poolManager, address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut);

    /// @param pm the pools' V4 PoolManager
    /// @param path hops in order; each hop's output currency is the next hop's input
    /// @param amountIn exact input amount. With ETH (currency 0x0): msg.value == amountIn
    /// @param minOut minimum that has to reach `to`
    /// @param to recipient (can't be this contract)
    /// @param deadline latest timestamp
    /// @return spent input used (< amountIn only if the first pool ran out of liquidity; the rest is refunded)
    /// @return out balance increase of `to`
    function swap(address pm, Hop[] calldata path, uint256 amountIn, uint256 minOut, address to, uint256 deadline)
        external payable returns (uint256 spent, uint256 out)
    {
        require(block.timestamp <= deadline, "expired");
        require(to != address(0) && to != address(this), "bad to");
        (address cin, address cout) = _check(pm, path, amountIn);
        if (cin == address(0)) require(msg.value == amountIn, "bad value");
        else require(msg.value == 0, "no eth");

        uint256 before = _balance(cout, to);
        _tstore(T_PM, uint256(uint160(pm)));
        _tstore(T_PAYER, uint256(uint160(msg.sender)));
        bytes memory payload = abi.encode(false, path, amountIn, to);
        _tstore(T_DATA, uint256(keccak256(payload)));
        IPM(pm).unlock(payload);
        // the PoolManager had to go through unlockCallback, which records what it settled
        require(_tload(T_DATA) == 0, "no callback");
        spent = _tload(T_SPENT);
        require(spent <= amountIn, "overpaid");
        _tstore(T_PM, 0);
        _tstore(T_PAYER, 0);
        _tstore(T_SPENT, 0);

        out = _balance(cout, to) - before;
        require(out >= minOut, "slippage");
        if (cin == address(0) && spent < amountIn) _sendEth(msg.sender, amountIn - spent);
        emit Swapped(msg.sender, pm, cin, cout, spent, out);
    }

    /// @notice Exact quote (with the hook's fees). Call it with eth_call: it moves no funds. Not `view`: it runs the real
    ///         swap inside unlock and reads the result from the revert.
    function quote(address pm, Hop[] calldata path, uint256 amountIn) external returns (uint256 spent, uint256 out) {
        _check(pm, path, amountIn);
        _tstore(T_PM, uint256(uint160(pm)));
        bytes memory payload = abi.encode(true, path, amountIn, address(0));
        _tstore(T_DATA, uint256(keccak256(payload)));
        try IPM(pm).unlock(payload) {
            revert("no quote");
        } catch (bytes memory r) {
            _tstore(T_PM, 0);
            _tstore(T_DATA, 0);
            if (r.length != 68 || bytes4(r) != Quoted.selector) _bubble(r);
            assembly { spent := mload(add(r, 36)) out := mload(add(r, 68)) }
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        address pm = address(uint160(_tload(T_PM)));
        require(pm != address(0) && msg.sender == pm, "not pm");
        uint256 hd = _tload(T_DATA);
        // exactly what the router sent to unlock, and single use per swap / quote
        require(hd != 0 && hd == uint256(keccak256(data)), "bad data");
        _tstore(T_DATA, 0);
        (bool quoting, Hop[] memory path, uint256 amountIn, address to) = abi.decode(data, (bool, Hop[], uint256, address));

        uint256 amt = amountIn; uint256 spent;
        for (uint256 i; i < path.length; i++) {
            Hop memory h = path[i];
            int256 d = IPM(pm).swap(h.key, SwapParams(h.zeroForOne, -int256(amt), h.zeroForOne ? MIN_SQRT : MAX_SQRT), h.hookData);
            int128 a0 = int128(d >> 128); int128 a1 = int128(d);
            int128 paid = h.zeroForOne ? a0 : a1; int128 received = h.zeroForOne ? a1 : a0;
            require(paid <= 0 && received > 0, "zero out");
            uint256 used = uint256(uint128(-paid));
            if (i == 0) { require(used <= amt, "overpaid"); spent = used; }
            // mid-route, everything received has to go in
            else require(used == amt, "partial hop");
            amt = uint256(uint128(received));
        }
        if (quoting) revert Quoted(spent, amt);

        Hop memory p0 = path[0]; Hop memory pl = path[path.length - 1];
        address cin = p0.zeroForOne ? p0.key.currency0 : p0.key.currency1;
        address cout = pl.zeroForOne ? pl.key.currency1 : pl.key.currency0;
        if (spent > 0) {
            if (cin == address(0)) IPM(pm).settle{value: spent}();
            else {
                IPM(pm).sync(cin);
                _call(cin, abi.encodeWithSelector(0x23b872dd, address(uint160(_tload(T_PAYER))), pm, spent));
                IPM(pm).settle();
            }
        }
        IPM(pm).take(cout, to, amt);
        _tstore(T_SPENT, spent);
        return abi.encode(spent, amt);
    }

    function _check(address pm, Hop[] calldata path, uint256 amountIn) private view returns (address cin, address cout) {
        require(_tload(T_PM) == 0, "reentrant");
        require(pm.code.length > 0, "no pm");
        require(path.length > 0 && path.length <= 4, "bad path");
        require(amountIn > 0 && amountIn < 2 ** 127, "bad amount");
        for (uint256 i; i < path.length; i++) {
            PoolKey calldata k = path[i].key;
            require(k.currency0 < k.currency1, "bad key");
            address a = path[i].zeroForOne ? k.currency0 : k.currency1;
            if (i == 0) cin = a; else require(a == cout, "broken path");
            cout = path[i].zeroForOne ? k.currency1 : k.currency0;
        }
        require(cin != cout, "same token");
    }

    function _balance(address c, address who) private view returns (uint256) {
        if (c == address(0)) return who.balance;
        (bool ok, bytes memory r) = c.staticcall(abi.encodeWithSelector(0x70a08231, who));
        require(ok && r.length >= 32, "balanceOf");
        return abi.decode(r, (uint256));
    }

    function _call(address t, bytes memory d) private {
        require(t.code.length > 0, "no token");
        (bool ok, bytes memory r) = t.call(d);
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "transfer failed");
    }

    function _sendEth(address to, uint256 v) private {
        (bool ok,) = to.call{value: v}("");
        require(ok, "eth refund");
    }

    function _bubble(bytes memory r) private pure { assembly { revert(add(r, 32), mload(r)) } }
    function _tstore(uint256 k, uint256 v) private { assembly { tstore(k, v) } }
    function _tload(uint256 k) private view returns (uint256 v) { assembly { v := tload(k) } }
}

interface IPM {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(GiwaV4Router.PoolKey memory key, GiwaV4Router.SwapParams memory params, bytes calldata hookData) external returns (int256);
    function settle() external payable returns (uint256);
    function sync(address currency) external;
    function take(address currency, address to, uint256 amount) external;
}
