// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./GiwaExecutor.sol";
import "./lib/GiwaMath.sol";
import "./lib/GiwaApprovals.sol";

/// @title GIWA Terminal — EIP-7702 wallet code: batched `execute` + signed 24/7 orders
/// @notice `execute` (batched calls from the wallet itself), `isValidSignature` (ERC-1271), receive/fallback and the
///         token receivers. Signed orders (EIP-712, gasless, no deposit) are executed by a registered keeper when
///         the price is met, calling `executeOrder` at the wallet's address:
///         - the wallet only TRANSFERS amountIn (ETH or tokens) to GiwaExecutor, which has no permissions over it, runs
///           the keeper's steps and returns everything; the wallet measures on ITS OWN balances what it received and lost;
///         - signed minimum output (amountIn × minPrice / 1e18), 1% fee (0.9% with a referrer) in the same tx, keeper
///           gas ≤ the signed maxGas; the referrers are part of the signature (the keeper can't change them or add itself);
///         - on-chain cancellation only by the wallet itself; each nonce works only once.
/// @dev    Security (the code runs AT the user's address):
///         - storage: ONLY the nonce bitmap, in the ERC-7201 slot "giwa.delegate.orders" (never slots 0..n: it doesn't
///           clash with whatever other delegated code leaves before or after). Treasury, vault, registry and executor
///           are immutable (they live in the code);
///         - reentrancy lock in transient storage (EIP-1153) in `executeOrder`;
///         - signature: ecrecover == address(this) (the wallet's own key), 65 bytes, low s, v 27/28, signer != 0;
///           domain with chainId and verifyingContract = the wallet (useless on another wallet or another chain);
///         - the nonce is marked used BEFORE any call (and if the tx reverts it stays free: a failed attempt doesn't
///           burn the order);
///         - any other code signing orders under this same EIP-712 domain ("GiwaDelegate", "1") MUST use the same slot
///           and the same bitmap (otherwise an already executed order could be replayed).
///         [audit 3, N-4] with feeInRoute it measures what ref1 and ref2 receive in the vault separately and requires
///         that ref2 doesn't exceed its share N2/(N1+N2) (+1 wei): a keeper can't pay the referrers the other way round
///         so that level 2 collects level 1's share.
///         Arbitrary calls: `execute` makes any call, but only when the wallet calls itself (its own key signs the tx).
///         `executeOrderDirect` makes exactly the calls the wallet's key signed. `executeOrder` never lets the keeper
///         call from the wallet: the keeper's steps run in GiwaExecutor, which only ever holds the order amount, and the
///         wallet checks the result on its own balances (minimum output, ETH / tokens lost, fee, gas).
///         Reentrancy: `executeOrder` / `executeOrderDirect` take a transient-storage lock (EIP-1153, LOCK) for the
///         whole order; the nonce is marked used before any external call; GiwaExecutor.run has its own transient lock
///         and requires the wallet to be inside its order (`inOrder`). The lock lives in transient storage so it can't
///         collide with the storage of other code the wallet may have been delegated to before.
///         Order lifetime : the signed `deadline` may be at most MAX_ORDER_TTL ahead of the execution time, and the
///         wallet can invalidate every order below a nonce at once (cancelOrdersBelow). Both live with the nonce bitmap in
///         the ERC-7201 namespace, so an order signed long ago can't come back to life after the wallet re-delegates.
///         Rounding: fees are rounded DOWN (a trade small enough may pay 0 fee); the wallet is never charged more than
///         the configured rate.
contract GiwaDelegate {
    /// @notice the most calls a DirectOrder may sign
    uint256 public constant MAX_DIRECT_CALLS = 8;
    uint16 public constant N1_BPS = 2500;
    uint16 public constant N2_BPS = 300;
    uint256 public constant PAY_GAS = 150_000;
    uint256 public constant PAY_GAS_MIN = 175_000;
    /// @notice [audit D-1] tolerance of the execution price against the signed trigger for stop loss (kind 3) and buy
    ///         on the way up (kind 1): with no oracle, it ties the execution to the price the market really gave in this tx
    uint16 public constant TRIGGER_TOL_BPS = 500;
    /// @notice the highest order kind (0 limit buy · 1 buy on the way up · 2 take profit · 3 stop loss)
    uint8 public constant MAX_KIND = 3;
    /// @notice an order's deadline may be at most this far ahead of the moment it is executed
    uint256 public constant MAX_ORDER_TTL = 30 days;
    bytes4 private constant ERC1271_OK = 0x1626ba7e;
    bytes4 private constant ERC1271_NO = 0xffffffff;
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @notice EIP-712 for orders. Domain: name "GiwaDelegate", version "1", chainId, verifyingContract = the wallet.
    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "Order(address token,bool buy,uint256 amount,uint16 bps,uint256 minPrice,uint256 maxGas,uint8 kind,uint256 trigger,uint40 deadline,uint256 nonce,address ref1,address ref2)");
    /// @notice EIP-712 for an order whose calls are signed: the same fields as Order, whether the route already pays
    ///         the fee, and the exact calls the wallet makes. `patch` (sale only): 0 = none, else the byte offset + 1 where
    ///         the sale amount (known only at execution when bps > 0) is written into `data` (the signed bytes there are
    ///         whatever the web put, usually zero).
    bytes32 public constant DIRECT_ORDER_TYPEHASH = keccak256(
        "DirectOrder(address token,bool buy,uint256 amount,uint16 bps,uint256 minPrice,uint256 maxGas,uint8 kind,uint256 trigger,uint40 deadline,uint256 nonce,address ref1,address ref2,bool feeInRoute,SignedCall[] calls)SignedCall(address to,uint256 value,bytes data,uint32 patch)");
    bytes32 public constant SIGNED_CALL_TYPEHASH = keccak256("SignedCall(address to,uint256 value,bytes data,uint32 patch)");
    bytes32 private constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("GiwaDelegate");
    bytes32 private constant DOMAIN_VERSION_HASH = keccak256("1");
    /// @dev ERC-7201: keccak256(abi.encode(uint256(keccak256("giwa.delegate.orders")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ORDERS_SLOT = 0xc2da5a99253d86444fe092d4e5684c840a34789ae20c8055310e2d8c3b7d1f00;
    /// @dev keccak256("giwa.delegate.lock") - 1 (transient storage)
    bytes32 private constant LOCK = 0x296832f0a914af427ede8c9d3a1f3bf359a85a86d77884e4b16822333044341e;

    IRefVaultD public immutable vault;
    IGiwaKeepersD public immutable keepers;
    GiwaExecutor public immutable executor;

    struct Call { address to; uint256 value; bytes data; }
    /// @notice a call of a DirectOrder, exactly as signed
    struct SignedCall { address to; uint256 value; bytes data; uint32 patch; }
    /// @dev what an order execution carries around: the fee settings read once, the keeper's gas and the route-fee flag
    struct Ctx { address treasury; uint16 bps; uint16 refBps; uint16 refShare; address cbTo; uint16 cbBps; uint256 gasPay; bool inRoute; }

    /// @notice A signed order. Always against ETH from the wallet's point of view (the keeper builds intermediate legs).
    /// @param token  the token bought or sold
    /// @param buy    true: ETH → token · false: token → ETH
    /// @param amount buy: ETH in wei WITHOUT the fee · sell: tokens (ignored if bps > 0)
    /// @param bps    sell: share of the balance at execution (10000 = all); 0 = use amount. Must be 0 on a buy
    /// @param minPrice minimum output per unit of input, 1e18 scale: minOut = amountIn × minPrice / 1e18
    ///                 (buy: tokens reaching the wallet; sell: NET ETH for the wallet, after fee and gas)
    /// @param maxGas maximum wei the keeper may charge for gas (from the wallet, in ETH)
    /// @param kind   0 limit buy · 1 limit buy on the way up · 2 take profit · 3 stop loss. Anything above 3 is
    ///               refused, and 0 / 1 must be buys, 2 / 3 sells
    /// @param trigger target price in wei per RAW token unit, 1e18 scale (the same units as minPrice on a sell):
    ///                ETH per whole token = trigger × 10^decimals / 1e36. The keeper uses it to fire and the contract
    ///                checks it for kind 1 and 3 (TRIGGER_TOL_BPS, audit D-1): stop loss → gross ETH received per unit
    ///                ≤ trigger + 5%; buy on the way up → ETH paid per unit ≥ trigger − 5%. There is no on-chain oracle:
    ///                for kinds 0 and 2 (which fire as soon as the price is at or better than the trigger) the moment
    ///                is the keeper's call and the user's protection is minPrice, which every kind enforces. The 5 %
    ///                tolerance of kinds 1 and 3 absorbs the price impact and fee of the execution itself
    /// @param deadline expires at this timestamp (inclusive); at most MAX_ORDER_TTL after the execution time
    /// @param nonce  bitmap index (word = nonce >> 8, bit = nonce & 255)
    /// @param ref1   level 1 referrer (0 = no referrer); ref2 level 2 (0 if none). Fixed at signing
    struct Order {
        address token; bool buy; uint256 amount; uint16 bps; uint256 minPrice; uint256 maxGas;
        uint8 kind; uint256 trigger; uint40 deadline; uint256 nonce; address ref1; address ref2;
    }

    /// @custom:storage-location erc7201:giwa.delegate.orders
    /// @dev `used` is the nonce bitmap (slot ORDERS_SLOT); `minNonce` follows it (slot ORDERS_SLOT + 1): every nonce
    ///      below it counts as cancelled. Never reorder these fields.
    struct OrdersStorage { mapping(uint256 => uint256) used; uint256 minNonce; }

    event Fee(address indexed asset, uint256 moved, uint256 fee, address ref1, address ref2);
    event RefSkipped(address indexed ref1, address indexed ref2, uint256 amount);
    /// @notice the wallet's cashback credited in the rewards vault in this trade (a share of the fee, never the referrers')
    event Cashback(address indexed to, uint256 amount);
    /// @notice amountIn: buy = ETH sent to the executor · sell = tokens sent to the executor.
    ///         amountOut: buy = tokens that reached the wallet · sell = NET ETH left to the wallet (after fee and gas).
    ///         fee: the one the wallet charged or, with feeInRoute, the one the route paid (measured in treasury + vault).
    ///         With feeInRoute the wallet does NOT emit Fee (the router already emits Swapped with its fee: no double count).
    event OrderExecuted(uint256 indexed nonce, address indexed token, bool buy, uint256 amountIn, uint256 amountOut, uint256 fee, uint256 gasPay, uint8 kind, uint256 trigger, bool feeInRoute);
    event OrderCancelled(uint256 indexed nonce);
    event OrdersCancelled(uint256 indexed word, uint256 mask);
    /// @notice every order with a nonce below `minNonce` is cancelled
    event OrdersCancelledBelow(uint256 minNonce);

    /// @dev the address of this implementation (the code wallets delegate to): plain ETH sent to it is refused
    address private immutable _self;

    /// @param vault_   the referral vault (fixed: the referrers' share can't be diverted)
    /// @param keepers_ GiwaKeepers: the keeper registry and the fee settings (treasury, fee ≤ 1 %)
    constructor(address vault_, address keepers_) {
        require(vault_.code.length > 0 && keepers_.code.length > 0, "zero");
        vault = IRefVaultD(vault_); keepers = IGiwaKeepersD(keepers_);
        (address t, uint16 b, uint16 rb) = IGiwaKeepersD(keepers_).feeConfig();
        require(t != address(0) && b <= 100 && rb <= b, "bad fee config");
        _self = address(this);
        executor = new GiwaExecutor();
    }

    /// @notice Where the platform fee goes now (GiwaKeepers.treasury).
    function treasury() public view returns (address t) { (t, , ) = keepers.feeConfig(); }

    /// @notice The fee settings now FOR THIS WALLET: treasury, fee and fee with a referrer, in bps (GiwaKeepers.feeFor, with
    ///         this wallet's discount if it has one).
    function feeConfig() external view returns (address t, uint16 b, uint16 rb) { (t, b, rb, , , ) = keepers.feeFor(address(this)); }

    /// @dev the fee settings for this wallet (its discount included), read once per call. A misconfigured registry can never
    ///      charge more than 1 %.
    function _ctx(uint256 gasPay, bool inRoute) private view returns (Ctx memory c) {
        (c.treasury, c.bps, c.refBps, c.refShare, c.cbTo, c.cbBps) = keepers.feeFor(address(this));
        if (c.cbTo == address(0) || c.cbTo == address(this)) c.cbBps = 0;
        require(c.treasury != address(0) && c.bps <= 100 && c.refBps <= c.bps && uint256(c.refShare) + c.cbBps <= 10000, "bad fee config");
        c.gasPay = gasPay; c.inRoute = inRoute;
    }

    /// @dev no cashback to an address that is a referrer of this same trade (GiwaRouter applies the same rule)
    function _noRefCashback(Ctx memory c, address r1, address r2) private pure {
        if (c.cbTo != address(0) && (c.cbTo == r1 || c.cbTo == r2)) { c.cbTo = address(0); c.cbBps = 0; }
    }

    function _bps(Order calldata o, Ctx memory c) private pure returns (uint16) { return o.ref1 == address(0) ? c.bps : c.refBps; }

    /// @notice A delegated wallet accepts ETH from anyone. The implementation contract itself has no owner and no way
    ///         to move ETH, so it refuses it (nothing can get locked there).
    receive() external payable { require(address(this) != _self, "implementation"); }

    /// @dev Same rule as receive for unknown calls with or without ETH (a delegated wallet keeps accepting them).
    fallback() external payable { require(address(this) != _self, "implementation"); }

    // =============================================================================================================
    //  execute: batched calls with the platform fee measured on the wallet's own balance
    // =============================================================================================================

    /// @param calls what the operation does, in order (e.g. approve + sell, or the buy)
    /// @param feeAsset address(0) = ETH; otherwise the token in which the fee is measured and charged
    /// @param isInput true = buy (fee on what goes out); false = sell (fee on what comes in)
    /// @param minMoved minimum that must have moved in feeAsset (send the real amount, not 1)
    function execute(Call[] calldata calls, address feeAsset, bool isInput, uint256 minMoved, address ref1, address ref2) external payable {
        require(msg.sender == address(this), "only self");
        Ctx memory c = _ctx(0, false);
        _noRefCashback(c, ref1, ref2);
        if (ref1 == address(0)) require(ref2 == address(0), "bad referrer");
        else require(ref1 != address(this) && ref2 != address(this) && ref1 != ref2 && ref1 != c.treasury, "bad referrer");
        uint256 before = _balance(feeAsset);
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory r) = calls[i].to.call{value: calls[i].value}(calls[i].data);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
        uint256 afterBal = _balance(feeAsset);
        // the referral discount only when the fee is in ETH: the vault pays referrers in ETH, so a token fee goes whole to
        // the treasury and is charged at the full rate (same rule as GiwaRouter when the route never touches WETH)
        uint16 bps = ref1 == address(0) || feeAsset != address(0) ? c.bps : c.refBps;
        uint256 moved; uint256 fee;
        if (isInput) { require(before > afterBal, "nothing spent"); moved = before - afterBal; fee = (moved * bps) / (10000 - bps); }
        else { require(afterBal > before, "nothing received"); moved = afterBal - before; fee = (moved * bps) / 10000; }
        require(moved >= minMoved, "too little");
        _collect(c, feeAsset, fee, ref1, ref2);
        emit Fee(feeAsset, moved, fee, ref1, ref2);
    }

    /// @notice ERC-1271: valid only if signed by this same wallet's key.
    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        if (sig.length != 65) return ERC1271_NO;
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) return ERC1271_NO;
        address signer = ecrecover(hash, v, r, s);
        return signer != address(0) && signer == address(this) ? ERC1271_OK : ERC1271_NO;
    }

    // =============================================================================================================
    //  24/7 orders
    // =============================================================================================================

    /// @notice Executes an order signed by this wallet. Only a registered keeper (GiwaKeepers).
    /// @param o      the order exactly as signed
    /// @param sig    EIP-712 signature of the wallet's key (r, s, v: 65 bytes)
    /// @param steps  the operation (the same one the web would do), run by GiwaExecutor with amountIn
    /// @param extra  intermediate tokens the executor returns in full to the wallet (e.g. the quote of a two-leg route)
    /// @param gasPay ETH the keeper (msg.sender) charges for gas: ≤ o.maxGas
    /// @param feeInRoute true if the route already pays the platform fee (e.g. it goes through GiwaRouter): the wallet
    ///        charges no other, but MEASURES that the treasury + the vault (in the name of the SIGNED referrers) received
    ///        during execution at least the fee due (base × 1% / 0.9%). So a malicious keeper can neither skip the fee
    ///        nor change the referrers by putting others in the router call (reverts "route fee").
    function executeOrder(Order calldata o, bytes calldata sig, GiwaExecutor.Step[] calldata steps, uint256 gasPay, address[] calldata extra, bool feeInRoute) external {
        require(keepers.isKeeper(msg.sender), "not keeper");
        _enter();

        Ctx memory c = _ctx(gasPay, feeInRoute);
        _noRefCashback(c, o.ref1, o.ref2);
        _checkOrder(o, c);
        require(_signer(hashOrder(o), sig) == address(this), "bad sig");
        _use(o.nonce);

        (uint256 amountIn, uint256 amountOut, uint256 fee) = o.buy ? _buy(o, steps, extra, c) : _sell(o, steps, extra, c);
        _emitExecuted(o, amountIn, amountOut, fee, gasPay, feeInRoute);

        assembly { tstore(LOCK, 0) }
    }

    /// @notice An order whose calls the person SIGNED (DirectOrder): the wallet itself makes exactly those calls, in
    ///         that order, and nothing else; the keeper only chooses WHEN (and its gas, ≤ maxGas). For tokens that can't
    ///         move before they graduate (the wallet trades with the curve itself) and for any market whose route is known
    ///         when signing. Everything is measured on the wallet's own balances, like executeOrder: buy → the token balance
    ///         rose ≥ minimum and the ETH spent ≤ amount; sell → the token balance dropped by > 0 and ≤ amountIn and the ETH
    ///         received pays fee + gas and leaves ≥ the minimum. The same fee, referrers, keeper gas, trigger checks (kind 1
    ///         / 3) and the same nonce bitmap as executeOrder. Every approve(spender, x) among the calls is put back to 0.
    /// @param feeInRoute signed: the route already pays the platform fee (e.g. a GiwaRouter swap); measured like executeOrder
    /// @param calls the signed calls. value only on a buy (in total ≤ amount); patch only on a sale (the amount is written
    ///              at data[patch − 1 .. +32]); none may target this wallet or the executor
    function executeOrderDirect(Order calldata o, bool feeInRoute, SignedCall[] calldata calls, bytes calldata sig, uint256 gasPay) external {
        require(keepers.isKeeper(msg.sender), "not keeper");
        _enter();

        Ctx memory c = _ctx(gasPay, feeInRoute);
        _noRefCashback(c, o.ref1, o.ref2);
        _checkOrder(o, c);
        require(calls.length > 0 && calls.length <= MAX_DIRECT_CALLS, "calls");
        require(_signer(hashDirectOrder(o, feeInRoute, calls), sig) == address(this), "bad sig");
        _use(o.nonce);

        (uint256 amountIn, uint256 amountOut, uint256 fee) = o.buy ? _buyDirect(o, calls, c) : _sellDirect(o, calls, c);
        _emitExecuted(o, amountIn, amountOut, fee, gasPay, feeInRoute);

        assembly { tstore(LOCK, 0) }
    }

    /// @dev the checks every order passes before its signature (executeOrder and executeOrderDirect)
    function _checkOrder(Order calldata o, Ctx memory c) private view {
        require(block.timestamp <= o.deadline, "expired");
        require(o.deadline <= block.timestamp + MAX_ORDER_TTL, "deadline too far");
        require(c.gasPay <= o.maxGas, "gas");
        // the token can't be address(0): _balance(0) would read ETH
        require(o.token != address(0), "token");
        // only the known kinds, each on its side: 0 / 1 buy, 2 / 3 sell
        require(o.kind <= MAX_KIND && (o.kind <= 1) == o.buy, "kind");
        if (o.ref1 == address(0)) require(o.ref2 == address(0), "bad referrer");
        else require(o.ref1 != address(this) && o.ref2 != address(this) && o.ref1 != o.ref2 && o.ref1 != c.treasury, "bad referrer");
        // [audit I-7] the executor is never a referrer: whatever is credited to it could be claimed in another order
        require(o.ref1 != address(executor) && o.ref2 != address(executor), "bad referrer");
    }

    /// @notice true only while this wallet is inside its own executeOrder (GiwaExecutor.run requires it).
    function inOrder() external view returns (bool) {
        uint256 lock;
        assembly { lock := tload(LOCK) }
        return lock == 1;
    }

    function _enter() private {
        uint256 lock;
        assembly { lock := tload(LOCK) }
        require(lock == 0, "reentrant");
        assembly { tstore(LOCK, 1) }
    }

    function _emitExecuted(Order calldata o, uint256 amountIn, uint256 amountOut, uint256 fee, uint256 gasPay, bool feeInRoute) private {
        emit OrderExecuted(o.nonce, o.token, o.buy, amountIn, amountOut, fee, gasPay, o.kind, o.trigger, feeInRoute);
    }

    /// @notice Cancels an order (only the wallet itself: a tx from the wallet to itself, or a call inside execute).
    function cancelOrder(uint256 nonce) external {
        require(msg.sender == address(this), "only self");
        _s().used[nonce >> 8] |= 1 << (nonce & 255);
        emit OrderCancelled(nonce);
    }

    /// @notice Cancels at once every nonce set in `mask` within the word `word` (nonce = word·256 + bit).
    function cancelOrders(uint256 word, uint256 mask) external {
        require(msg.sender == address(this), "only self");
        _s().used[word] |= mask;
        emit OrdersCancelled(word, mask);
    }

    /// @notice Cancels at once every order whose nonce is below `minNonce_` (only the wallet itself). The floor can
    ///         only go up. Use it to retire every order signed so far, e.g. before or after re-delegating the wallet.
    function cancelOrdersBelow(uint256 minNonce_) external {
        require(msg.sender == address(this), "only self");
        OrdersStorage storage $ = _s();
        require(minNonce_ > $.minNonce, "only up");
        $.minNonce = minNonce_;
        emit OrdersCancelledBelow(minNonce_);
    }

    /// @notice Every nonce below this is cancelled.
    function minNonce() external view returns (uint256) { return _s().minNonce; }

    /// @notice true if the nonce was already used or cancelled (one by one, or below minNonce).
    function orderUsed(uint256 nonce) external view returns (bool) {
        OrdersStorage storage $ = _s();
        return nonce < $.minNonce || ($.used[nonce >> 8] >> (nonce & 255)) & 1 == 1;
    }

    /// @notice The bitmap word `word` (bit i = nonce word·256 + i used / cancelled).
    function nonceBitmap(uint256 word) external view returns (uint256) { return _s().used[word]; }

    /// @notice EIP-712 domain separator of THIS wallet (verifyingContract = address(this)).
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, DOMAIN_VERSION_HASH, block.chainid, address(this)));
    }

    /// @notice ERC-5267: the domain orders are signed with.
    function eip712Domain() external view returns (bytes1 fields, string memory name, string memory version, uint256 chainId,
        address verifyingContract, bytes32 salt, uint256[] memory extensions) {
        return (hex"0f", "GiwaDelegate", "1", block.chainid, address(this), bytes32(0), new uint256[](0));
    }

    /// @notice The EIP-712 digest the wallet signs for order `o`.
    function hashOrder(Order calldata o) public view returns (bytes32) {
        return keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR(), keccak256(abi.encode(ORDER_TYPEHASH, o))));
    }

    /// @notice The EIP-712 digest the wallet signs for a DirectOrder (order `o` + feeInRoute + its exact calls).
    function hashDirectOrder(Order calldata o, bool feeInRoute, SignedCall[] calldata calls) public view returns (bytes32) {
        bytes32[] memory h = new bytes32[](calls.length);
        for (uint256 i; i < calls.length; i++) {
            SignedCall calldata s = calls[i];
            h[i] = keccak256(abi.encode(SIGNED_CALL_TYPEHASH, s.to, s.value, keccak256(s.data), s.patch));
        }
        bytes32 sh = keccak256(abi.encodePacked(abi.encode(DIRECT_ORDER_TYPEHASH, o), abi.encode(feeInRoute, keccak256(abi.encodePacked(h)))));
        return keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR(), sh));
    }

    // ---- direct: the wallet itself makes the signed calls ----
    /// @dev the signed calls FROM the wallet, in order. patch (sale only) writes amountIn at data[patch − 1 ..]. Value only on
    ///      a buy, in total ≤ amount. Every permission granted among them (approve / increaseAllowance of any calldata
    ///      length, setApprovalForAll, Permit2 approve: GiwaApprovals) is taken back at the end, read after the patch.
    function _runDirect(Order calldata o, SignedCall[] calldata calls, uint256 amountIn) private {
        uint256 value;
        bytes[] memory resets = new bytes[](calls.length);
        for (uint256 i; i < calls.length; i++) {
            SignedCall calldata s = calls[i];
            require(s.to != address(this) && s.to != address(executor), "bad call");
            require(o.buy || s.value == 0, "no value");
            bytes memory d = s.data;
            if (s.patch != 0) {
                require(!o.buy, "bad patch");
                uint256 off = uint256(s.patch) - 1;
                require(off >= 4 && off + 32 <= d.length, "bad patch");
                assembly { mstore(add(add(d, 32), off), amountIn) }
            }
            (resets[i], ) = GiwaApprovals.revokeCall(d);
            value += s.value;
            (bool ok, bytes memory r) = s.to.call{value: s.value}(d);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
        if (o.buy) require(value <= o.amount, "value");
        for (uint256 i; i < calls.length; i++) {
            if (resets[i].length == 0) continue;
            // Deliberately unchecked: the signed call already succeeded, and a token that rejects a revoke to 0 (some
            // revert on approve(…, 0) or don't implement the function) must not undo an order that met every check.
            // The revoke only ever lowers a permission the wallet itself granted in this same order.
            (bool revoked, ) = calls[i].to.call(resets[i]);
            revoked;
        }
    }

    function _buyDirect(Order calldata o, SignedCall[] calldata calls, Ctx memory c) private returns (uint256 amountIn, uint256 got, uint256 fee) {
        amountIn = o.amount;
        require(amountIn > 0 && o.bps == 0, "amount");
        uint256 eth0 = address(this).balance;
        uint256[4] memory p0;
        if (c.inRoute) p0 = _paid(o, c);
        uint256 spent;
        (got, spent) = _runBuyDirect(o, calls);
        if (c.inRoute) {
            // the fee was already paid inside the route (it is included in spent)
            fee = _routeFee(o, p0, spent, c);
            _payGas(c.gasPay);
            require(eth0 <= address(this).balance + amountIn + c.gasPay, "spent too much");
        } else {
            uint16 bps = _bps(o, c);
            fee = (spent * bps) / (10000 - bps);
            _collectOrder(o, spent, fee, c);
            // the wallet didn't lose more ETH than signed (amountIn + fee + gas)
            require(eth0 <= address(this).balance + amountIn + fee + c.gasPay, "spent too much");
        }
    }

    /// @dev makes the signed buy → (tokens received, ETH spent), with the minimum and the kind 1 trigger checked
    function _runBuyDirect(Order calldata o, SignedCall[] calldata calls) private returns (uint256 got, uint256 spent) {
        uint256 eth0 = address(this).balance;
        uint256 tok0 = _balance(o.token);
        _runDirect(o, calls, o.amount);
        uint256 tok1 = _balance(o.token);
        got = tok1 > tok0 ? tok1 - tok0 : 0;
        require(got > 0, "nothing received");
        require(got >= _minOut(o.amount, o.minPrice), "too little");
        uint256 eth1 = address(this).balance;
        spent = eth0 > eth1 ? eth0 - eth1 : 0;
        require(spent <= o.amount, "spent too much");
        if (o.kind == 1) require(GiwaMath.mulDiv(spent, 1e18, got) >= GiwaMath.mulDiv(o.trigger, 10000 - TRIGGER_TOL_BPS, 10000), "trigger");
    }

    function _sellDirect(Order calldata o, SignedCall[] calldata calls, Ctx memory c) private returns (uint256 amountIn, uint256 net, uint256 fee) {
        uint256 eth0 = address(this).balance;
        uint256[4] memory p0;
        if (c.inRoute) p0 = _paid(o, c);
        uint256 received;
        (amountIn, received) = _runSellDirect(o, calls);
        (net, fee) = _settleSell(o, p0, amountIn, received, c);
        require(address(this).balance >= eth0 + net, "spent too much");
    }

    /// @dev sells from the wallet with the signed calls → (amountIn, ETH received), with the kind 3 trigger checked
    function _runSellDirect(Order calldata o, SignedCall[] calldata calls) private returns (uint256 amountIn, uint256 received) {
        require(o.bps <= 10000, "bps");
        uint256 tok0 = _balance(o.token);
        amountIn = o.bps == 0 ? o.amount : (tok0 * o.bps) / 10000;
        require(amountIn > 0 && amountIn <= tok0, "amount");
        uint256 eth0 = address(this).balance;
        _runDirect(o, calls, amountIn);
        uint256 tok1 = _balance(o.token);
        uint256 sold = tok0 > tok1 ? tok0 - tok1 : 0;
        require(sold > 0, "nothing sold");
        require(sold <= amountIn, "token lost");
        received = address(this).balance > eth0 ? address(this).balance - eth0 : 0;
        require(received > 0, "nothing received");
        // [audit D-1] stop loss: gross ETH per unit sold ≤ trigger + 5%
        if (o.kind == 3) require(GiwaMath.mulDiv(received, 1e18, sold) <= GiwaMath.mulDiv(o.trigger, 10000 + TRIGGER_TOL_BPS, 10000), "trigger");
    }

    /// @dev a sale's fee and gas (executeOrder and executeOrderDirect) → (net ETH left to the wallet, fee)
    function _settleSell(Order calldata o, uint256[4] memory p0, uint256 amountIn, uint256 received, Ctx memory c) private returns (uint256 net, uint256 fee) {
        // with feeInRoute what was received is already net of the router's fee: the wallet charges nothing and measures the route's
        fee = c.inRoute ? _routeFee(o, p0, received, c) : (received * _bps(o, c)) / 10000;
        uint256 own = c.inRoute ? 0 : fee;
        require(received >= own + c.gasPay, "too little");
        net = received - own - c.gasPay;
        require(net >= _minOut(amountIn, o.minPrice), "too little");
        if (c.inRoute) _payGas(c.gasPay);
        else _collectOrder(o, received, fee, c);
    }

    // ---- buy: ETH → token ----
    function _buy(Order calldata o, GiwaExecutor.Step[] calldata steps, address[] calldata extra, Ctx memory c)
        private returns (uint256 amountIn, uint256 got, uint256 fee)
    {
        amountIn = o.amount;
        require(amountIn > 0 && o.bps == 0, "amount");
        uint256 eth0 = address(this).balance;
        uint256[4] memory p0;
        if (c.inRoute) p0 = _paid(o, c);
        uint256 ethBack;
        (got, ethBack) = _runBuy(o, steps, extra);
        require(got >= _minOut(amountIn, o.minPrice), "too little");
        // fee on the ETH that really went out (if the launchpad refunded part, on less), like execute.
        // [audit A-1] what went out = amountIn − what the EXECUTOR returned (not the balance: ETH arriving by another path doesn't count)
        uint256 spent = ethBack >= amountIn ? 0 : amountIn - ethBack;
        // [audit D-1] buy on the way up: paid per unit (with the route's fee, if any) ≥ trigger − 5%: it doesn't buy far
        // below the target, so the market really had to rise
        if (o.kind == 1) require(GiwaMath.mulDiv(spent, 1e18, got) >= GiwaMath.mulDiv(o.trigger, 10000 - TRIGGER_TOL_BPS, 10000), "trigger");
        if (c.inRoute) {
            // the fee was already paid inside the route (it is included in spent)
            fee = _routeFee(o, p0, spent, c);
            _payGas(c.gasPay);
            require(eth0 <= address(this).balance + amountIn + c.gasPay, "spent too much");
        } else {
            uint16 bps = _bps(o, c);
            fee = (spent * bps) / (10000 - bps);
            _collectOrder(o, spent, fee, c);
            // the wallet didn't lose more ETH than signed (amountIn + fee + gas)
            require(eth0 <= address(this).balance + amountIn + fee + c.gasPay, "spent too much");
        }
    }

    /// @dev sends amountIn to the executor, runs the steps and returns how many of the order's tokens reached the wallet
    /// @dev [audit A-1] counts ONLY what the executor delivered (min with the balance): tokens reaching the wallet by
    ///      another path during the steps (an airdrop / vesting anyone can claim in its name) don't pay the order
    function _runBuy(Order calldata o, GiwaExecutor.Step[] calldata steps, address[] calldata extra) private returns (uint256 got, uint256 ethBack) {
        uint256 tok0 = _balance(o.token);
        uint256 tokBack;
        (tokBack, ethBack) = executor.run{value: o.amount}(steps, o.token, extra);
        uint256 tok1 = _balance(o.token);
        got = tok1 > tok0 ? tok1 - tok0 : 0;
        if (tokBack < got) got = tokBack;
        require(got > 0, "nothing received");
    }

    // ---- sell: token → ETH ----
    function _sell(Order calldata o, GiwaExecutor.Step[] calldata steps, address[] calldata extra, Ctx memory c)
        private returns (uint256 amountIn, uint256 net, uint256 fee)
    {
        uint256 eth0 = address(this).balance;
        uint256[4] memory p0;
        if (c.inRoute) p0 = _paid(o, c);
        uint256 received;
        (amountIn, received) = _runSell(o, steps, extra);
        (net, fee) = _settleSell(o, p0, amountIn, received, c);
        require(address(this).balance >= eth0 + net, "spent too much");
    }

    /// @dev transfers amountIn tokens to the executor, runs the steps and returns (amountIn, ETH received by the wallet)
    function _runSell(Order calldata o, GiwaExecutor.Step[] calldata steps, address[] calldata extra) private returns (uint256 amountIn, uint256 received) {
        require(o.bps <= 10000, "bps");
        uint256 tok0 = _balance(o.token);
        amountIn = o.bps == 0 ? o.amount : (tok0 * o.bps) / 10000;
        require(amountIn > 0, "amount");
        uint256 eth0 = address(this).balance;
        _transfer(o.token, address(executor), amountIn);
        (, uint256 ethBack) = executor.run(steps, o.token, extra);
        // the wallet's token balance dropped by at most amountIn (whatever wasn't sold comes back)
        require(_balance(o.token) + amountIn >= tok0, "token lost");
        // [audit A-1] only the ETH the EXECUTOR returned counts (min with the balance): the user's own ETH arriving by
        // another path during the steps (e.g. an expired deposit anyone can return to them) doesn't pay the sell
        received = address(this).balance > eth0 ? address(this).balance - eth0 : 0;
        if (ethBack < received) received = ethBack;
        require(received > 0, "nothing received");
        if (o.kind == 3) _sellTrigger(o, tok0, received);
    }

    /// @dev [audit D-1] stop loss: the gross ETH received per unit SOLD (what the balance dropped) ≤ trigger + 5%: it
    ///      doesn't sell far above the stop, so the market really had to drop
    function _sellTrigger(Order calldata o, uint256 tok0, uint256 received) private view {
        uint256 t1 = _balance(o.token);
        uint256 sold = tok0 > t1 ? tok0 - t1 : 0;
        require(sold > 0 && GiwaMath.mulDiv(received, 1e18, sold) <= GiwaMath.mulDiv(o.trigger, 10000 + TRIGGER_TOL_BPS, 10000), "trigger");
    }

    /// @dev fee (with referrers, like execute) + gas to the keeper + the Fee event (the same one execute emits)
    function _collectOrder(Order calldata o, uint256 moved, uint256 fee, Ctx memory c) private {
        _collect(c, address(0), fee, o.ref1, o.ref2);
        _payGas(c.gasPay);
        emit Fee(address(0), moved, fee, o.ref1, o.ref2);
    }

    /// @dev The treasury's ETH and what the vault credited to EACH SIGNED referrer and to the wallet's cashback address (to
    ///      measure a route's fee): [0] treasury · [1] ref1 · [2] ref2 · [3] cashback (only if it isn't one of the referrers).
    ///      [audit 3, N-4] separately (they used to be added up).
    function _paid(Order calldata o, Ctx memory c) private view returns (uint256[4] memory p) {
        p[0] = c.treasury.balance;
        if (o.ref1 != address(0)) p[1] = IRefVaultBalD(address(vault)).balanceOf(o.ref1);
        if (o.ref2 != address(0)) p[2] = IRefVaultBalD(address(vault)).balanceOf(o.ref2);
        if (c.cbBps > 0 && c.cbTo != o.ref1 && c.cbTo != o.ref2) p[3] = IRefVaultBalD(address(vault)).balanceOf(c.cbTo);
    }

    /// @dev the referrers' part of `fee` with this wallet's referral share, split 25 : 3 (default share: 25 % / 25 % + 3 %)
    function _refPart(uint256 fee, uint16 share, bool two) private pure returns (uint256) {
        uint256 a1 = (fee * share * N1_BPS) / (uint256(N1_BPS + N2_BPS) * 10000);
        return two ? a1 + (fee * share * N2_BPS) / (uint256(N1_BPS + N2_BPS) * 10000) : a1;
    }

    /// @dev feeInRoute: what the route paid during execution must be ≥ base × bps / 10000 (the fee settings, like
    ///      execute). With no fee, or with referrers other than the signed ones, it falls short and reverts.
    ///      [audit A-3] and the TREASURY must have received at least its share (the fee minus the referrers' 25% / 28%,
    ///      −2 wei rounding): a keeper can't send the whole fee to the referrer with vault.pay.
    ///      [audit 3, N-4] and ref2 gets no more than its share N2/(N1+N2) of the referrers' part (+1 wei rounding; the
    ///      vault splits a2 = value × N2/(N1+N2) rounded down): the levels can't be crossed.
    ///      with this wallet's own referral share, and its cashback paid by the route counts too (at most its share of
    ///      what was paid, +1 wei): the treasury may then get that much less.
    ///      and the SIGNED referrers together must have received at least their part of what is owed (the smaller
    ///      of the wallet's share and the default 28 %, −2 wei rounding): a keeper can't leave them out and send the whole
    ///      fee to the treasury. A route whose vault payment is skipped (RefSkipped in GiwaRouter) therefore reverts here;
    ///      the order is not burned and the keeper can run it without feeInRoute, where the wallet pays the referrers
    ///      itself (and its own RefSkipped fallback applies).
    function _routeFee(Order calldata o, uint256[4] memory p0, uint256 base, Ctx memory c) private view returns (uint256 paid) {
        uint256[4] memory d = _paid(o, c);
        // d[i] becomes what each one received during this execution
        for (uint256 i; i < 4; i++) { require(d[i] >= p0[i], "route fee"); d[i] -= p0[i]; }
        paid = d[0] + d[1] + d[2] + d[3];
        uint256 owed = (base * _bps(o, c)) / 10000;
        require(paid >= owed && (paid > 0 || owed == 0), "route fee");
        require(d[3] <= (paid * c.cbBps) / 10000 + 1, "route fee");
        require(d[0] + _refCap(o, c, owed) + d[3] + 2 >= owed, "route fee");
        require(d[2] <= ((d[1] + d[2]) * N2_BPS) / (N1_BPS + N2_BPS) + 1, "route fee");
        require(d[1] + d[2] + 2 >= _refFloor(o, c, owed), "route fee");
    }

    /// @dev the most the signed referrers may take of `owed`: up to the larger of the wallet's share and the default 28 % (a
    ///      router whose executor is not registered in GiwaKeepers applies the default profile; they are the signed ones)
    function _refCap(Order calldata o, Ctx memory c, uint256 owed) private pure returns (uint256) {
        if (o.ref1 == address(0)) return 0;
        uint16 sh = c.refShare > N1_BPS + N2_BPS ? c.refShare : N1_BPS + N2_BPS;
        return _refPart(owed, sh, o.ref2 != address(0));
    }

    /// @dev the least the signed referrers must receive of `owed`: the smaller of the wallet's share and the default
    ///      28 % (whichever profile the router applied, it pays them at least this), split 25 : 3 when there is a ref2
    function _refFloor(Order calldata o, Ctx memory c, uint256 owed) private pure returns (uint256) {
        if (o.ref1 == address(0)) return 0;
        uint16 sh = c.refShare < N1_BPS + N2_BPS ? c.refShare : N1_BPS + N2_BPS;
        return _refPart(owed, sh, o.ref2 != address(0));
    }

    /// @dev amountIn × minPrice / 1e18 (without overflow); 0 is not accepted (an order with no minimum would be a blank cheque)
    function _minOut(uint256 amountIn, uint256 minPrice) private pure returns (uint256 m) {
        m = GiwaMath.mulDiv(amountIn, minPrice, 1e18);
        require(m > 0, "min out");
    }

    function _use(uint256 nonce) private {
        OrdersStorage storage $ = _s();
        require(nonce >= $.minNonce, "used");
        uint256 bit = 1 << (nonce & 255);
        uint256 w = $.used[nonce >> 8];
        require(w & bit == 0, "used");
        $.used[nonce >> 8] = w | bit;
    }

    function _s() private pure returns (OrdersStorage storage $) { assembly { $.slot := ORDERS_SLOT } }

    /// @dev Same rules as isValidSignature: 65 bytes, low s, v 27/28; address(0) if invalid.
    function _signer(bytes32 hash, bytes calldata sig) private pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) return address(0);
        return ecrecover(hash, v, r, s);
    }

    function _payGas(uint256 gasPay) private {
        if (gasPay == 0) return;
        (bool ok, ) = msg.sender.call{value: gasPay}("");
        require(ok, "gas pay");
    }

    function _transfer(address t, address to, uint256 v) private {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSelector(IERC20D.transfer.selector, to, v));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "transfer");
    }

    function _balance(address a) private view returns (uint256) { return a == address(0) ? address(this).balance : IERC20D(a).balanceOf(address(this)); }

    /// @dev the fee: the referrers' part (this wallet's referral share, 25 : 3) and its cashback to the vault, the rest to the
    ///      treasury. A token fee goes whole to the treasury (the vault pays in ETH).
    function _collect(Ctx memory c, address asset, uint256 fee, address r1, address r2) private {
        if (fee == 0) return;
        address treasury_ = c.treasury;
        if (asset != address(0)) {
            (bool ok, bytes memory r) = asset.call(abi.encodeWithSelector(IERC20D.transfer.selector, treasury_, fee));
            require(ok && (r.length == 0 || abi.decode(r, (bool))), "fee token");
            return;
        }
        uint256 ref;
        if (r1 != address(0)) {
            ref = _refPart(fee, c.refShare, r2 != address(0));
            if (ref > 0) {
                require(gasleft() >= PAY_GAS_MIN, "gas too low for referral");
                try vault.pay{value: ref, gas: PAY_GAS}(r1, r2) {} catch { emit RefSkipped(r1, r2, ref); ref = 0; }
            }
        }
        uint256 cb = (fee * c.cbBps) / 10000;
        if (cb > 0) {
            require(gasleft() >= PAY_GAS_MIN, "gas too low for cashback");
            try vault.pay{value: cb, gas: PAY_GAS}(c.cbTo, address(0)) { emit Cashback(c.cbTo, cb); } catch { emit RefSkipped(c.cbTo, address(0), cb); cb = 0; }
        }
        (bool ok2, ) = treasury_.call{value: fee - ref - cb}("");
        require(ok2, "fee eth");
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) { return this.onERC721Received.selector; }
    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) { return this.onERC1155Received.selector; }
    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata) external pure returns (bytes4) { return this.onERC1155BatchReceived.selector; }
    /// @notice ERC-165: 0x01ffc9a7 ERC-165 · 0x150b7a02 ERC-721 receiver · 0x4e2312e0 ERC-1155 receiver · 0x1626ba7e ERC-1271
    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x01ffc9a7 || id == 0x150b7a02 || id == 0x4e2312e0 || id == 0x1626ba7e;
    }
}

interface IERC20D { function balanceOf(address) external view returns (uint256); function transfer(address, uint256) external returns (bool); }
interface IRefVaultD { function pay(address n1, address n2) external payable; }
interface IRefVaultBalD { function balanceOf(address) external view returns (uint256); }
interface IGiwaKeepersD {
    function isKeeper(address) external view returns (bool);
    function feeConfig() external view returns (address, uint16, uint16);
    function feeFor(address wallet) external view returns (address, uint16, uint16, uint16, address, uint16);
}
