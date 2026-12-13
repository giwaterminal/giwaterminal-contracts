// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./GiwaOwned.sol";

/// @title GIWA Terminal — keeper registry and fee settings
/// @notice - `isKeeper(a)`: who may call `executeOrder` / `executeOrderDirect` on wallets (GiwaDelegate checks it on every
///           order).
///         - `feeConfig()`: the treasury and the platform fee that GiwaDelegate and GiwaRouter charge. The fee can never be
///           set above MAX_FEE_BPS (1 %), and the fee with a referrer never above the fee without one. So the owner can
///           LOWER the fee or move the treasury without a redeploy, and can never charge users more than 1 %.
///         - `feeFor(wallet)`: the same with that wallet's discount (levels, promos, VIP): a share OFF the fee set per wallet by
///           the owner or by the fee manager (e.g. the terminal's levels bot). A discount can only lower the fee.
///         - a fee profile per wallet, every part set on its own by the owner or the fee manager:
///             · discount: a share OFF the fee;
///             · referral share: how much of the fee goes to the trade's referrers (default 28 % = 25 % level 1 + 3 % level 2;
///               0 = none, everything to the treasury; more for a partner), always split 25 : 3 between the two levels;
///             · cashback: a share of the fee credited in the SAME trade to the wallet's own cashback address in the rewards
///               vault. Only the wallet ITSELF chooses that address (setCashbackTo), so a stolen manager key can't send anyone's
///               cashback to itself.
///           Referral share + cashback never exceed 100 % of the fee; the rest is the treasury's.
///         Two-step ownership (GiwaOwned = Ownable2Step + guardian). On mainnet the owner is a timelock: every change
///         waits for the delay and is visible on-chain. REMOVING a keeper can also be done instantly by the guardian.
/// @dev    A keeper can NOT withdraw funds: it only executes orders signed by each wallet's owner, within what was signed
///         (minimum output, gas cap, deadline, referrers). The worst a malicious keeper can do is execute at the worst
///         allowed price (minPrice) and charge up to maxGas: that is why joining the registry goes through the owner.
///         Referral share: the SPLIT between the two levels (25 : 3) and the referral vault are fixed in the contracts
///         that pay them, but the SIZE of the referrers' share is a per-wallet setting here: the owner or the fee
///         manager may set it anywhere from 0 % (no referral payout, the whole fee to the treasury) to 100 % of the fee
///         (default 28 %). That is a commercial setting of the platform's own fee, never a charge on the user: it can't
///         raise the fee, and ETH already credited in the vault can't be moved by anyone but its account.
///         Trust model (centralization): the owner (a timelock on mainnet, proposer = the team's Safe) can add or
///         remove keepers and executors, move the treasury, lower the fee (never above MAX_FEE_BPS) and appoint the fee
///         manager; every change emits an event and waits for the timelock delay. The guardian (a Safe, no delay) can
///         only REMOVE keepers / executors and the fee manager. See README "Trust model".
contract GiwaKeepers is GiwaOwned {
    uint16 public constant MAX_FEE_BPS = 100;

    mapping(address => bool) public isKeeper;
    /// @notice where the platform fee goes (EOA, Safe or any contract that always accepts ETH)
    address public treasury;
    /// @notice the fee in bps (100 = 1 %) and the fee when the trade has a referrer (≤ feeBps)
    uint16 public feeBps;
    uint16 public feeRefBps;
    /// @notice per-wallet discount, in bps OF the fee (2000 = 20 % off · 10000 = no fee at all). 0 = the normal fee
    mapping(address => uint16) public discountBps;
    /// @notice who may set discounts, referral and cashback shares besides the owner (address(0) = nobody). It never
    ///         touches funds
    address public feeManager;
    /// @notice the default referral share of the fee (25 % level 1 + 3 % level 2), in bps OF the fee
    uint16 public constant DEFAULT_REF_SHARE_BPS = 2800;
    /// @notice per-wallet cashback share, in bps OF the fee (set by the owner or the fee manager)
    mapping(address => uint16) public cashbackBps;
    /// @dev per-wallet referral share + 1 (0 = the default)
    mapping(address => uint16) private _refShare;
    /// @notice where each wallet's cashback is credited in the rewards vault (chosen by the wallet itself; 0 = no cashback)
    mapping(address => address) public cashbackTo;
    /// @notice GiwaExecutors whose current wallet GiwaRouter may read to apply that wallet's fee profile (set by the
    ///         owner to the executor of each GiwaDelegate in use)
    mapping(address => bool) public isExecutor;

    event Keeper(address indexed k, bool on);
    event FeeManagerChanged(address indexed previousManager, address indexed newManager);
    event Discount(address indexed wallet, uint16 bps);
    event CashbackShare(address indexed wallet, uint16 bps);
    event RefShare(address indexed wallet, uint16 bps);
    event CashbackTo(address indexed wallet, address indexed to);
    event TreasuryChanged(address indexed previousTreasury, address indexed newTreasury);
    event FeesChanged(uint16 feeBps, uint16 feeRefBps);
    event Executor(address indexed e, bool on);

    constructor(address owner_, address guardian_, address[] memory initial, address treasury_) GiwaOwned(owner_, guardian_) {
        for (uint256 i; i < initial.length; i++) {
            require(initial[i] != address(0), "zero keeper");
            isKeeper[initial[i]] = true;
            emit Keeper(initial[i], true);
        }
        _setTreasury(treasury_);
        _setFees(100, 90);
    }

    /// @notice One read for the contracts that charge the fee.
    function feeConfig() external view returns (address, uint16, uint16) { return (treasury, feeBps, feeRefBps); }

    /// @notice The fee profile of one wallet: the treasury · the fee and the fee with a referrer (after its discount) · the
    ///         referrers' share of the fee (both levels, split 25 : 3) · its cashback address and share (0 / 0 = none).
    function feeFor(address wallet) external view returns (address t, uint16 bps, uint16 refBps, uint16 refShare, address cbTo, uint16 cbBps) {
        uint256 d = discountBps[wallet];
        t = treasury;
        bps = d == 0 ? feeBps : uint16((uint256(feeBps) * (10000 - d)) / 10000);
        refBps = d == 0 ? feeRefBps : uint16((uint256(feeRefBps) * (10000 - d)) / 10000);
        refShare = refShareOf(wallet);
        cbTo = cashbackTo[wallet];
        // a cashback address that is (now) the treasury earns nothing: the fee is the treasury's anyway
        cbBps = cbTo == address(0) || cbTo == t ? 0 : cashbackBps[wallet];
        if (cbBps == 0) cbTo = address(0);
    }

    /// @notice How much of this wallet's fee goes to its referrers (both levels), in bps of the fee.
    function refShareOf(address wallet) public view returns (uint16) { uint16 x = _refShare[wallet]; return x == 0 ? DEFAULT_REF_SHARE_BPS : x - 1; }

    /// @notice The same referral share for several wallets, in bps OF the fee: any value from 0 (no referral payout, the
    ///         whole fee to the treasury) to 10000 (the whole fee to the referrers), as long as referral share + cashback
    ///         share ≤ 100 %. Owner or fee manager; at most 500 at once.
    function setRefShare(address[] calldata wallets, uint16 bps) external { _refShares(wallets, bps, false); }

    /// @notice Back to the default referral share (28 %) for several wallets. Owner or fee manager.
    function resetRefShare(address[] calldata wallets) external { _refShares(wallets, 0, true); }

    function _refShares(address[] calldata wallets, uint16 bps, bool reset) private {
        _manager(wallets.length);
        require(bps <= 10000, "bad referral share");
        for (uint256 i; i < wallets.length; i++) {
            address w = wallets[i];
            require(w != address(0), "zero wallet");
            uint16 sh = reset ? DEFAULT_REF_SHARE_BPS : bps;
            require(uint256(sh) + cashbackBps[w] <= 10000, "over 100 %");
            _refShare[w] = reset ? 0 : bps + 1;
            emit RefShare(w, sh);
        }
    }

    function _manager(uint256 n) private view {
        require(msg.sender == owner || (msg.sender == feeManager && feeManager != address(0)), "not fee manager");
        require(n <= 500, "too many");
    }

    /// @notice Who may set discounts, referral and cashback shares besides the owner. To leave only the owner, use
    ///         revokeFeeManager.
    function setFeeManager(address m) external onlyOwner {
        require(m != address(0), "zero manager");
        emit FeeManagerChanged(feeManager, m);
        feeManager = m;
    }

    /// @notice Remove the fee manager at once: owner or guardian (de-escalation: a stolen manager key stops here).
    function revokeFeeManager() external onlyOwnerOrGuardian { emit FeeManagerChanged(feeManager, address(0)); feeManager = address(0); }

    /// @notice The same discount for several wallets (0 = back to the normal fee). Owner or fee manager; at most 500 at once.
    function setDiscounts(address[] calldata wallets, uint16 bps) external {
        _manager(wallets.length);
        require(bps <= 10000, "bad discount");
        for (uint256 i; i < wallets.length; i++) {
            require(wallets[i] != address(0), "zero wallet");
            discountBps[wallets[i]] = bps;
            emit Discount(wallets[i], bps);
        }
    }

    /// @notice The same cashback share for several wallets (0 = none). Owner or fee manager; at most 500 at once.
    function setCashbackBps(address[] calldata wallets, uint16 bps) external {
        _manager(wallets.length);
        require(bps <= 10000, "bad cashback");
        for (uint256 i; i < wallets.length; i++) {
            require(wallets[i] != address(0), "zero wallet");
            require(uint256(bps) + refShareOf(wallets[i]) <= 10000, "over 100 %");
            cashbackBps[wallets[i]] = bps;
            emit CashbackShare(wallets[i], bps);
        }
    }

    /// @notice The CALLING wallet chooses where its cashback is credited (its cashback address in the rewards vault).
    ///         address(0) = no cashback. Never the wallet itself (the vault refuses a credit from and to the same address).
    function setCashbackTo(address to) external {
        require(to != msg.sender && to != address(this) && to != treasury, "bad cashback address");
        cashbackTo[msg.sender] = to;
        emit CashbackTo(msg.sender, to);
    }

    function setKeeper(address k, bool on) external onlyOwner {
        require(k != address(0), "zero keeper");
        require(!on || k != treasury, "keeper is the treasury");
        isKeeper[k] = on;
        emit Keeper(k, on);
    }

    /// @notice Register / remove a GiwaExecutor (the `executor()` of a GiwaDelegate in use). Only the owner.
    ///         An executor is trusted to report its running wallet (GiwaRouter applies that wallet's fee profile), so it
    ///         must be a contract and can't be the treasury or a keeper.
    function setExecutor(address e, bool on) external onlyOwner {
        require(e != address(0), "zero executor");
        require(!on || e.code.length > 0, "not a contract");
        require(!on || (e != treasury && !isKeeper[e]), "bad executor");
        isExecutor[e] = on;
        emit Executor(e, on);
    }

    /// @notice Remove an executor at once: owner or guardian (de-escalation: GiwaRouter then charges it the default fee).
    function revokeExecutor(address e) external onlyOwnerOrGuardian {
        isExecutor[e] = false;
        emit Executor(e, false);
    }

    /// @notice Remove a keeper: owner or guardian (de-escalation only).
    function revokeKeeper(address k) external onlyOwnerOrGuardian {
        isKeeper[k] = false;
        emit Keeper(k, false);
    }

    /// @notice New treasury. It must always accept ETH: if it rejects it, every trade with a fee reverts.
    function setTreasury(address t) external onlyOwner { _setTreasury(t); }

    /// @notice New fee (capped at MAX_FEE_BPS; the fee with a referrer can't be higher than the one without). 0 = no fee.
    function setFees(uint16 bps, uint16 refBps) external onlyOwner { _setFees(bps, refBps); }

    function _setTreasury(address t) private {
        require(t != address(0) && t != address(this), "bad treasury");
        require(!isKeeper[t], "treasury is a keeper");
        emit TreasuryChanged(treasury, t);
        treasury = t;
    }

    function _setFees(uint16 bps, uint16 refBps) private {
        require(bps <= MAX_FEE_BPS && refBps <= bps, "bad fee");
        feeBps = bps; feeRefBps = refBps;
        emit FeesChanged(bps, refBps);
    }
}
