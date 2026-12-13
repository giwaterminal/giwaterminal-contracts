// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title GIWA Terminal — V2 / V3 swap router
/// @notice V2 and V3 pools of any factory, 1 to 4 hops, on-chain platform fee, exact V3 callback, deadline, no owner (only
///         the fee settings, capped at 1 %, are read from GiwaKeepers):
///         1. V2: the real input into the pair is min(balance − reserve, what the router sent and arrived). Pairs that
///            hold balance outside their reserves (Joseon, ~0.05 ETH) don't make it ask for too much ("K").
///         2. Leftovers: at the end only what THIS tx left over (balance delta) goes back to msg.sender, never the
///            router's previous balance. Whatever someone sends to the router by mistake can't be taken by the next one
///            who builds a route through a fake pool: it can only be swept to the treasury (sweep, anyone can call it).
///         3. Token → token fee in ETH: if the route goes through WETH (or starts with WETH as a token), the fee is
///            taken at that point, turned into ETH and shared with referrers just like buys and sells. Only when the
///            route does NOT touch WETH is the fee 1% of the input token to the treasury (no referrers).
///         4. Referrals: a minimum gas is required before paying the vault and a fixed gas is forwarded; if the payment
///            still fails, RefSkipped(r1, r2, amount) is emitted (it is never diverted silently).
/// @dev Fees: from GiwaKeepers.feeConfig() — 1% (0.9% with a referrer) unless the owner lowers it; never above 1 %. 25% of
///      the fee to level 1 and 3% to level 2, to the vault (fixed). `minOut` is measured at `to` and is already net of fee.
///      The vault and the fee-settings contract are immutable; the treasury (read from the settings) must always accept
///      ETH (EOA or Safe).
///      Rounding: every fee is rounded DOWN, so a tiny enough trade pays 0 fee; the user is never charged more than the
///      configured rate.
///      Output: `out` is the balance increase of `to` (ETH: to.balance, so a recipient contract that forwards ETH on
///      receipt reads a lower increase and the swap reverts on minOut; it can never read higher).
///      Trust (centralization): the fee profile applied is GiwaKeepers.feeFor(msg.sender), or, when msg.sender is a
///      GiwaExecutor registered there by the owner (timelock), that of the wallet it reports as running. A registered
///      executor is therefore trusted to report its wallet truthfully; the guardian can de-register one at once.
///      Reentrancy: swap, sweep and the quotes take a transient-storage lock; the V3 callback only pays the pool this
///      call is swapping with, exactly the amount requested, once.
contract GiwaRouter {
    /// @dev kind 2 = V2 pair, 3 = V3 pool
    struct Hop { address pool; uint8 kind; address tokenIn; address tokenOut; }

    uint16 public constant N1_BPS = 2500;
    uint16 public constant N2_BPS = 300;
    /// @notice Gas forwarded to vault.pay (more than enough: ~110k worst case, 5 new slots) and the minimum gasleft
    ///         before calling it (PAY_GAS·64/63 + call cost): with less, the tx reverts instead of skipping the referrer.
    uint256 public constant PAY_GAS = 150_000;
    uint256 public constant PAY_GAS_MIN = 175_000;

    uint160 private constant MIN_SQRT = 4295128739 + 1;
    uint160 private constant MAX_SQRT = 1461446703485210103287273052203988822378723970342 - 1;
    uint256 private constant NONE = type(uint256).max;

    uint256 private constant T_LOCK = 1;
    uint256 private constant T_POOL = 2;
    uint256 private constant T_PAYER = 3;
    uint256 private constant T_TOKEN = 4;
    uint256 private constant T_AMT = 5;
    uint256 private constant T_QUOTE = 6;

    /// @notice GiwaKeepers: feeConfig() = (treasury, fee bps, fee bps with a referrer)
    IFeeConfigR public immutable config;
    IVaultR public immutable vault;
    /// @notice The wrapped-native tokens (WETH) this router may wrap / unwrap. Written ONLY in the constructor and never
    ///         changed afterwards (there is deliberately no setter: no one can add a fake wrapper later).
    mapping(address => bool) public isWrapper;

    error Quoted(uint256 out);

    event Swapped(address indexed sender, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, uint256 fee, address ref1);
    event RefSkipped(address indexed ref1, address indexed ref2, uint256 amount);
    event Cashback(address indexed to, uint256 amount);
    event Swept(address indexed token, uint256 amount);

    /// @dev what a swap carries: the fee settings read once
    struct Fees { address treasury; uint16 bps; uint16 full; uint16 refShare; address cbTo; uint16 cbBps; }

    constructor(address[] memory wrappers, address _config, address _vault) {
        require(_config.code.length > 0, "bad config");
        require(_vault.code.length > 0, "bad vault");
        config = IFeeConfigR(_config); vault = IVaultR(_vault);
        _fees(false);
        for (uint256 i; i < wrappers.length; i++) { require(wrappers[i].code.length > 0, "bad wrapper"); isWrapper[wrappers[i]] = true; }
    }

    /// @notice Where the platform fee goes now.
    function treasury() public view returns (address t) { (t, , ) = config.feeConfig(); }
    /// @notice The fee now in bps (100 = 1 %) and the fee with a referrer.
    function FEE_BPS() external view returns (uint16 b) { (, b, ) = config.feeConfig(); }
    function FEE_REF_BPS() external view returns (uint16 b) { (, , b) = config.feeConfig(); }

    /// @dev the fee settings for the caller (its discount included; a misconfigured registry can never charge more than
    ///      1 %); bps = the rate of this swap. A 24/7 order through the router is called by GiwaExecutor: if that
    ///      executor is registered in GiwaKeepers, the profile is the one of the wallet whose order is running
    function _fees(bool withRef) private view returns (Fees memory f) {
        uint16 b; uint16 rb;
        (f.treasury, b, rb, f.refShare, f.cbTo, f.cbBps) = config.feeFor(_feeOwner());
        if (f.cbTo == address(0) || f.cbTo == address(this)) f.cbBps = 0;
        require(f.treasury != address(0) && b <= 100 && rb <= b && uint256(f.refShare) + f.cbBps <= 10000, "bad fee config");
        f.full = b; f.bps = withRef ? rb : b;
    }

    /// @dev whose fee profile applies: msg.sender, or the running wallet of a registered GiwaExecutor
    function _feeOwner() private view returns (address w) {
        w = msg.sender;
        if (config.isExecutor(msg.sender)) {
            address x = IExecR(msg.sender).wallet();
            if (x != address(0)) w = x;
        }
    }

    modifier nonReentrant() { require(_tl(T_LOCK) == 0, "reentrant"); _ts(T_LOCK, 1); _; _ts(T_LOCK, 0); }

    /// @param path hops in order; path[i].tokenIn == path[i-1].tokenOut
    /// @param amountIn total the user puts in, fee included. With ETH: == msg.value and path[0].tokenIn is a wrapper
    /// @param minOut minimum that has to reach `to`, net of fee (in ETH if unwrapOut, else in the final token)
    /// @param unwrapOut the last token is a wrapper and is delivered as ETH
    /// @param ref1 direct referrer (0 = no referrer); can't be msg.sender nor `to`
    /// @param ref2 the referrer's referrer (only with ref1)
    /// @param deadline latest execution timestamp
    function swap(Hop[] calldata path, uint256 amountIn, uint256 minOut, address to, bool unwrapOut, address ref1, address ref2, uint256 deadline)
        external payable nonReentrant returns (uint256 out)
    {
        require(block.timestamp <= deadline, "expired");
        require(path.length > 0 && path.length <= 4, "bad path");
        require(to != address(0) && to != address(this), "bad to");
        require(amountIn > 0, "zero in");
        _checkRefs(ref1, ref2, to);
        if (unwrapOut) require(isWrapper[path[path.length - 1].tokenOut], "not a wrapper");
        uint256[] memory pre = _snap(path);
        uint256 fee;
        (out, fee) = _swapFee(path, amountIn, to, unwrapOut, ref1, ref2);
        require(out >= minOut, "slippage");
        _refund(path, pre);
        emit Swapped(msg.sender, path[0].tokenIn, path[path.length - 1].tokenOut, amountIn, out, fee, ref1);
    }

    /// @dev the swap with this trade's fee settings, and the fee shared out (when it is in ETH)
    function _swapFee(Hop[] calldata path, uint256 amountIn, address to, bool unwrapOut, address ref1, address ref2) private returns (uint256 out, uint256 fee) {
        Fees memory f = _fees(ref1 != address(0));
        bool feeEth;
        (out, fee, feeEth) = _swap(path, amountIn, to, unwrapOut, f);
        if (feeEth) _collect(fee, ref1, ref2, f);
    }

    struct Input { uint256 amt; uint256 fee; uint256 feeHop; address payer; bool feeEth; }

    function _swap(Hop[] calldata path, uint256 amountIn, address to, bool unwrapOut, Fees memory f)
        private returns (uint256 out, uint256, bool)
    {
        address tokenOut = path[path.length - 1].tokenOut;
        uint256 before = unwrapOut ? to.balance : _bal(tokenOut, to);
        Input memory e = _input(path, amountIn, unwrapOut, f);
        uint256 feeMid;
        (e.amt, feeMid) = _route(path, e.amt, e.payer, e.feeHop, f.bps);
        if (e.feeHop != NONE) e.fee = feeMid;
        if (unwrapOut) {
            IWETHR(tokenOut).withdraw(e.amt);
            // sell: fee on the ETH obtained
            if (msg.value == 0) { e.fee = (e.amt * f.bps) / 10000; e.amt -= e.fee; e.feeEth = true; }
            _sendEth(to, e.amt);
            out = to.balance - before;
        } else {
            _send(tokenOut, to, e.amt);
            out = _bal(tokenOut, to) - before;
        }
        return (out, e.fee, e.feeEth);
    }

    /// @dev Input fee by swap type; returns what goes into the route, who pays the first hop and whether the fee is
    ///      taken mid-route (feeHop).
    function _input(Hop[] calldata path, uint256 amountIn, bool unwrapOut, Fees memory f) private returns (Input memory e) {
        uint16 bps = f.bps;
        e.amt = amountIn; e.payer = msg.sender; e.feeHop = NONE;
        if (msg.value > 0) {
            // buy with ETH: fee on the ETH before the swap
            require(isWrapper[path[0].tokenIn] && amountIn == msg.value, "bad value");
            e.fee = (amountIn * bps) / 10000; e.amt = amountIn - e.fee; e.feeEth = true;
            IWETHR(path[0].tokenIn).deposit{value: e.amt}();
            e.payer = address(this);
        } else if (!unwrapOut) {
            // token → token
            if (isWrapper[path[0].tokenIn]) {
                // WETH comes in (as a token): fee in WETH → ETH
                e.fee = (amountIn * bps) / 10000; e.amt = amountIn - e.fee; e.feeEth = true;
                if (e.fee > 0) {
                    _call(path[0].tokenIn, abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), e.fee));
                    IWETHR(path[0].tokenIn).withdraw(e.fee);
                }
            } else {
                e.feeHop = _feeHop(path);
                if (e.feeHop == NONE) {
                    // the route doesn't touch WETH: the full fee in the input token
                    e.fee = (amountIn * f.full) / 10000; e.amt = amountIn - e.fee;
                    if (e.fee > 0) _call(path[0].tokenIn, abi.encodeWithSelector(0x23b872dd, msg.sender, f.treasury, e.fee));
                } else {
                    // taken in WETH mid-route (in _route)
                    e.feeEth = true;
                }
            }
        }
    }

    function _route(Hop[] calldata path, uint256 amt, address payer, uint256 feeHop, uint16 bps) private returns (uint256, uint256 fee) {
        for (uint256 i; i < path.length; i++) {
            Hop calldata h = path[i];
            if (i > 0) require(h.tokenIn == path[i - 1].tokenOut, "broken path");
            require(h.tokenIn != h.tokenOut, "bad hop");
            require(h.pool.code.length > 0, "no pool");
            if (h.kind == 2) amt = _v2(h, amt, payer);
            else if (h.kind == 3) amt = _v3(h, amt, payer);
            else revert("bad kind");
            require(amt > 0, "zero out");
            if (i == feeHop) {
                // token → WETH → token: fee in ETH here
                fee = (amt * bps) / 10000; amt -= fee;
                if (fee > 0) IWETHR(h.tokenOut).withdraw(fee);
            }
            payer = address(this);
        }
        return (amt, fee);
    }

    /// @dev First intermediate hop that ends in a wrapper (not the last one); NONE if the route doesn't go through WETH.
    function _feeHop(Hop[] calldata path) private view returns (uint256) {
        for (uint256 i; i + 1 < path.length; i++) if (isWrapper[path[i].tokenOut]) return i;
        return NONE;
    }

    function _checkRefs(address ref1, address ref2, address to) private view {
        if (ref1 == address(0)) { require(ref2 == address(0), "bad referrer"); return; }
        require(ref1 != msg.sender && ref1 != to && ref1 != address(this) && ref1 != ref2, "bad referrer");
        require(ref2 == address(0) || (ref2 != msg.sender && ref2 != to && ref2 != address(this)), "bad referrer");
    }

    /// @dev 25% (+3% with level 2) of the fee to the vault, the rest to the treasury. With a guaranteed minimum gas: if
    ///      the vault still rejects it, everything goes to the treasury and the RefSkipped event is left.
    /// @dev the referrers' part follows the caller's referral share (split 25 : 3), and its cashback (a share of the fee)
    ///      goes to its cashback address in the vault
    function _collect(uint256 fee, address r1, address r2, Fees memory f) private {
        if (fee == 0) return;
        uint256 ref;
        if (r1 != address(0)) {
            uint256 den = uint256(N1_BPS + N2_BPS) * 10000;
            ref = (fee * f.refShare * N1_BPS) / den + (r2 != address(0) ? (fee * f.refShare * N2_BPS) / den : 0);
            if (ref > 0) {
                require(gasleft() >= PAY_GAS_MIN, "gas too low for referral");
                try vault.pay{value: ref, gas: PAY_GAS}(r1, r2) {} catch { emit RefSkipped(r1, r2, ref); ref = 0; }
            }
        }
        // no cashback to an address that is a referrer of this same trade (it would mix the two credits)
        uint256 cb = f.cbTo == r1 || f.cbTo == r2 ? 0 : (fee * f.cbBps) / 10000;
        if (cb > 0) {
            require(gasleft() >= PAY_GAS_MIN, "gas too low for cashback");
            try vault.pay{value: cb, gas: PAY_GAS}(f.cbTo, address(0)) { emit Cashback(f.cbTo, cb); } catch { emit RefSkipped(f.cbTo, address(0), cb); cb = 0; }
        }
        _sendEth(f.treasury, fee - ref - cb);
    }

    /// @dev The router's balances of the route's tokens BEFORE anything moves.
    function _snap(Hop[] calldata path) private view returns (uint256[] memory pre) {
        pre = new uint256[](path.length);
        for (uint256 i; i < path.length; i++) pre[i] = _bal(path[i].tokenIn, address(this));
    }
    /// @dev Only what this tx left over goes back to the payer; the previous balance is untouched (see sweep).
    function _refund(Hop[] calldata path, uint256[] memory pre) private {
        for (uint256 i; i < path.length; i++) {
            address t = path[i].tokenIn;
            uint256 b = _bal(t, address(this));
            if (b > pre[i]) _send(t, msg.sender, b - pre[i]);
        }
    }

    /// @notice Whatever was left in the router between transactions (sent by mistake / forced) belongs to nobody: it
    ///         is sent in full to the treasury. Anyone can call it; the destination is fixed. token = address(0) for ETH.
    function sweep(address token) external nonReentrant {
        uint256 b;
        address t = treasury();
        if (token == address(0)) { b = address(this).balance; _sendEth(t, b); }
        else { b = _bal(token, address(this)); if (b > 0) _send(token, t, b); }
        emit Swept(token, b);
    }

    // ---- quotes (call with eth_call; they move no funds)

    /// @notice What the last hop gives out for `amountIn`, WITHOUT the platform fee (V2: formula with 0.3%).
    ///         Not `view`: a V3 hop is quoted by calling the pool's swap and reading the result from the revert.
    function quote(Hop[] calldata path, uint256 amountIn) external nonReentrant returns (uint256 out) {
        require(path.length > 0 && path.length <= 4, "bad path");
        (out, ) = _quote(path, amountIn, NONE, 0);
    }

    /// @notice With the fee exactly like swap(): `out` is what `to` would receive. `fee` in ETH, except token → token
    ///         through a route that doesn't touch WETH (then in the input token).
    /// @param ethIn the buy is paid with ETH (msg.value) · unwrapOut ends in ETH · withRef there is a ref1
    function quoteSwap(Hop[] calldata path, uint256 amountIn, bool ethIn, bool unwrapOut, bool withRef)
        external nonReentrant returns (uint256 out, uint256 fee)
    {
        require(path.length > 0 && path.length <= 4, "bad path");
        Fees memory f = _fees(withRef);
        uint16 bps = f.bps;
        if (ethIn || (!unwrapOut && isWrapper[path[0].tokenIn])) {
            fee = (amountIn * bps) / 10000;
            (out, ) = _quote(path, amountIn - fee, NONE, bps);
        } else if (unwrapOut) {
            (out, ) = _quote(path, amountIn, NONE, bps);
            fee = (out * bps) / 10000; out -= fee;
        } else {
            uint256 h = _feeHop(path);
            if (h == NONE) { fee = (amountIn * f.full) / 10000; (out, ) = _quote(path, amountIn - fee, NONE, bps); }
            else (out, fee) = _quote(path, amountIn, h, bps);
        }
    }

    function _quote(Hop[] calldata path, uint256 amt, uint256 feeHop, uint16 bps) private returns (uint256, uint256 fee) {
        for (uint256 i; i < path.length; i++) {
            Hop calldata h = path[i];
            if (i > 0) require(h.tokenIn == path[i - 1].tokenOut, "broken path");
            require(h.pool.code.length > 0, "no pool");
            if (h.kind == 2) {
                IPairR p = IPairR(h.pool);
                bool zeroIn = h.tokenIn == p.token0();
                require(zeroIn ? p.token1() == h.tokenOut : (p.token0() == h.tokenOut && p.token1() == h.tokenIn), "pair mismatch");
                (uint112 r0, uint112 r1, ) = p.getReserves();
                (uint256 rIn, uint256 rOut) = zeroIn ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
                uint256 withFee = amt * 9970;
                amt = (withFee * rOut) / (rIn * 10000 + withFee);
            } else if (h.kind == 3) {
                amt = _v3Quote(h, amt);
            } else revert("bad kind");
            if (i == feeHop) { fee = (amt * bps) / 10000; amt -= fee; }
        }
        return (amt, fee);
    }
    function _v3Quote(Hop calldata h, uint256 amt) private returns (uint256 out) {
        IPoolR p = IPoolR(h.pool);
        bool zeroForOne = h.tokenIn == p.token0();
        require(zeroForOne ? p.token1() == h.tokenOut : (p.token0() == h.tokenOut && p.token1() == h.tokenIn), "pool mismatch");
        require(amt > 0 && amt <= uint256(type(int256).max), "bad amount");
        _ts(T_POOL, uint160(h.pool)); _ts(T_AMT, amt); _ts(T_QUOTE, 1);
        try p.swap(address(this), zeroForOne, int256(amt), zeroForOne ? MIN_SQRT : MAX_SQRT, "") { revert("quote failed"); }
        catch (bytes memory r) {
            _ts(T_POOL, 0); _ts(T_AMT, 0); _ts(T_QUOTE, 0);
            if (r.length != 36 || bytes4(r) != Quoted.selector) assembly { revert(add(r, 32), mload(r)) }
            assembly { out := mload(add(r, 36)) }
        }
    }

    // ---- V2: the token is sent to the pair and the output requested; each fork's fee is tried from low to high.
    //      Real input = min(balance − reserve, what reached the pair in this transfer): a pair holding balance outside
    //      its reserves doesn't make the router ask for too much; a taxed token counts only what arrived.
    function _v2(Hop calldata h, uint256 amt, address payer) private returns (uint256) {
        IPairR p = IPairR(h.pool);
        address t0 = p.token0();
        bool zeroIn = h.tokenIn == t0;
        require(zeroIn ? p.token1() == h.tokenOut : (t0 == h.tokenOut && p.token1() == h.tokenIn), "pair mismatch");
        uint256 b0 = _bal(h.tokenIn, h.pool);
        _pay(h.tokenIn, payer, h.pool, amt);
        (uint256 inReal, uint256 rIn, uint256 rOut) = _inputV2(p, zeroIn, h.tokenIn, b0);
        uint256 before = _bal(h.tokenOut, address(this));
        require(_v2Swap(p, zeroIn, inReal, rIn, rOut), "v2 swap failed");
        return _bal(h.tokenOut, address(this)) - before;
    }
    /// @dev min(balance − reserve, what arrived in this transfer)
    function _inputV2(IPairR p, bool zeroIn, address tokenIn, uint256 b0) private view returns (uint256 inReal, uint256 rIn, uint256 rOut) {
        uint256 b1 = _bal(tokenIn, address(p));
        (uint112 r0, uint112 r1, ) = p.getReserves();
        (rIn, rOut) = zeroIn ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 arrived = b1 - b0;
        uint256 excess = b1 > rIn ? b1 - rIn : 0;
        inReal = arrived < excess ? arrived : excess;
        require(inReal > 0, "nothing in");
    }
    function _v2Swap(IPairR p, bool zeroIn, uint256 inReal, uint256 rIn, uint256 rOut) private returns (bool) {
        uint16[9] memory fees = [uint16(20), 25, 30, 50, 100, 200, 300, 500, 1000];
        for (uint256 i; i < fees.length; i++) {
            uint256 withFee = inReal * (10000 - fees[i]);
            uint256 o = (withFee * rOut) / (rIn * 10000 + withFee);
            if (o == 0) return false;
            try p.swap(zeroIn ? 0 : o, zeroIn ? o : 0, address(this), "") { return true; } catch {}
        }
        return false;
    }

    // ---- V3: exact input; the pool calls the callback and is paid EXACTLY `amt`, once
    function _v3(Hop calldata h, uint256 amt, address payer) private returns (uint256) {
        IPoolR p = IPoolR(h.pool);
        address t0 = p.token0();
        bool zeroForOne = h.tokenIn == t0;
        require(zeroForOne ? p.token1() == h.tokenOut : (t0 == h.tokenOut && p.token1() == h.tokenIn), "pool mismatch");
        require(amt <= uint256(type(int256).max), "too big");
        uint256 before = _bal(h.tokenOut, address(this));
        _ts(T_POOL, uint160(h.pool)); _ts(T_PAYER, uint160(payer)); _ts(T_TOKEN, uint160(h.tokenIn)); _ts(T_AMT, amt);
        p.swap(address(this), zeroForOne, int256(amt), zeroForOne ? MIN_SQRT : MAX_SQRT, "");
        require(_tl(T_POOL) == 0, "no callback");
        return _bal(h.tokenOut, address(this)) - before;
    }
    function _cb(int256 a0, int256 a1) private {
        address pool = address(uint160(_tl(T_POOL)));
        require(msg.sender == pool && pool != address(0), "bad callback");
        uint256 owed = a0 > 0 ? uint256(a0) : (a1 > 0 ? uint256(a1) : 0);
        require(owed == _tl(T_AMT), "bad amount");
        if (_tl(T_QUOTE) != 0) {
            uint256 outAmt = a0 < 0 ? uint256(-a0) : (a1 < 0 ? uint256(-a1) : 0);
            revert Quoted(outAmt);
        }
        address payer = address(uint160(_tl(T_PAYER))); address token = address(uint160(_tl(T_TOKEN)));
        _ts(T_POOL, 0); _ts(T_PAYER, 0); _ts(T_TOKEN, 0); _ts(T_AMT, 0);
        _pay(token, payer, msg.sender, owed);
    }
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external { _cb(a0, a1); }
    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata) external { _cb(a0, a1); }
    function algebraSwapCallback(int256 a0, int256 a1, bytes calldata) external { _cb(a0, a1); }

    // ---- helpers
    function _pay(address token, address payer, address to, uint256 amt) private {
        if (payer == address(this)) _send(token, to, amt);
        else _call(token, abi.encodeWithSelector(0x23b872dd, payer, to, amt));
    }
    function _send(address token, address to, uint256 amt) private { _call(token, abi.encodeWithSelector(0xa9059cbb, to, amt)); }
    function _call(address token, bytes memory data) private {
        require(token.code.length > 0, "not a token");
        (bool ok, bytes memory r) = token.call(data);
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "transfer failed");
    }
    function _sendEth(address to, uint256 v) private { if (v == 0) return; (bool ok, ) = to.call{value: v}(""); require(ok, "eth send failed"); }
    function _bal(address token, address who) private view returns (uint256) { return IERC20R(token).balanceOf(who); }
    function _tl(uint256 s) private view returns (uint256 v) { assembly { v := tload(s) } }
    function _ts(uint256 s, uint256 v) private { assembly { tstore(s, v) } }

    receive() external payable { require(isWrapper[msg.sender], "no direct eth"); }
}

interface IERC20R { function balanceOf(address) external view returns (uint256); }
interface IWETHR { function deposit() external payable; function withdraw(uint256) external; }
interface IFeeConfigR {
    function feeConfig() external view returns (address, uint16, uint16);
    function feeFor(address wallet) external view returns (address, uint16, uint16, uint16, address, uint16);
    function isExecutor(address) external view returns (bool);
}
interface IExecR { function wallet() external view returns (address); }
interface IVaultR { function pay(address n1, address n2) external payable; }
interface IPairR {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}
interface IPoolR {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data) external returns (int256, int256);
}
