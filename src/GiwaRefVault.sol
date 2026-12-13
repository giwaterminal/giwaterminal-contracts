// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./GiwaOwned.sol";

/// @title GIWA Terminal — referral fee vault
/// @notice Holds the referral share (and the cashback) of every trade fee until each account claims it:
///         - claim(): the account itself, to its own address (at least `minClaim`, unless emergency mode is on);
///         - claimTo(): anyone relays an EIP-712 "GIWA Terminal Rewards" signature of the account (an EOA key, or
///           ERC-1271 if the account is a contract) that names the destination (at least `minClaim`, unless emergency);
///         - withdrawTo(): the account itself, to ANY destination it chooses and with NO minimum. It is the way out
///           for an account that can't receive ETH (a contract without receive) or holds less than `minClaim`.
///         Deposits can NOT be paused: pay() can never be switched off. What share of each trade's fee reaches this
///         vault is decided in GiwaKeepers (per-wallet referral share, 0 to 100 % of the fee, default 28 %); once ETH
///         is credited here it belongs to the credited account and nobody else can move it.
///         Two-step ownership and, on mainnet, the owner is a timelock. The guardian (no timelock) can only TURN ON
///         emergency mode (withdrawals with no minimum); turning it off goes through the owner.
/// @dev Nobody can take someone else's money, not even the owner. The owner can only: emergency mode, the minimum
///      withdrawal of claim / claimTo (capped at MAX_MIN_CLAIM = 0.01 ETH; withdrawTo ignores it), rescue ETH that
///      belongs to nobody (force-sent, balance − totalOwed) and transfer ownership.
///      pay() stays open to anyone: crediting a referrer requires sending real ETH that becomes theirs (a donation;
///      it only inflates their "earned" stat). It is not limited to the router / delegate because the Delegate
///      (EIP-7702) pays from each user's own address.
///      Reentrancy: claim, claimTo, withdrawTo and sweepExcess share a storage lock and zero the balance before the
///      ETH transfer (checks-effects-interactions).
contract GiwaRefVault is GiwaOwned {
    uint256 public constant MAX_MIN_CLAIM = 0.01 ether;
    uint256 public constant N1_BPS = 2500;
    uint256 public constant N2_BPS = 300;
    bytes32 public constant CLAIM_TYPEHASH = keccak256("Claim(address account,address to,uint256 nonce,uint256 deadline)");
    bytes32 private constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("GIWA Terminal Rewards");
    bytes32 private constant VERSION_HASH = keccak256("1");
    bytes4 private constant ERC1271_OK = 0x1626ba7e;
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    uint256 public minClaim;
    bool public emergency;
    uint256 public totalOwed;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) public earned;
    mapping(address => uint256) public nonces;
    uint256 private lock = 1;
    uint256 private immutable _cachedChainId;
    bytes32 private immutable _cachedDomainSeparator;
    address private immutable _cachedThis;

    event Credited(address indexed to, address indexed from, uint256 amount, uint8 level);
    event Claimed(address indexed to, uint256 amount);
    event ClaimedTo(address indexed account, address indexed to, uint256 amount);
    event Emergency(bool on);
    event Swept(address indexed to, uint256 amount);
    event MinClaim(uint256 amount);

    modifier nonReentrant() { require(lock == 1, "reentrant"); lock = 2; _; lock = 1; }

    constructor(address _owner, address _guardian, uint256 _minClaim) GiwaOwned(_owner, _guardian) {
        require(_minClaim <= MAX_MIN_CLAIM, "min too high");
        minClaim = _minClaim; emit MinClaim(_minClaim);
        _cachedChainId = block.chainid;
        _cachedThis = address(this);
        _cachedDomainSeparator = _buildDomainSeparator();
    }

    /// @notice EIP-712 domain separator ("GIWA Terminal Rewards", "1", chain id, this vault). Cached, and recomputed if
    ///         the chain id differs from the one at deployment (a fork), so a signature is never valid on two chains.
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        if (block.chainid == _cachedChainId && address(this) == _cachedThis) return _cachedDomainSeparator;
        return _buildDomainSeparator();
    }

    function _buildDomainSeparator() private view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    /// @notice The referral share of a trade's fee. n2 = 0 when the direct referrer has no referrer of their own.
    ///         Split n1 : n2 = 25 : 3 (n2 gets value × 3 / 28 rounded down, n1 the rest: no wei is lost).
    function pay(address n1, address n2) external payable {
        require(msg.value > 0, "no value");
        require(n1 != address(0) && n1 != msg.sender && n2 != msg.sender && n1 != n2, "bad referrer");
        uint256 a2 = n2 == address(0) ? 0 : (msg.value * N2_BPS) / (N1_BPS + N2_BPS);
        uint256 a1 = msg.value - a2;
        balanceOf[n1] += a1; earned[n1] += a1;
        emit Credited(n1, msg.sender, a1, 1);
        if (a2 > 0) { balanceOf[n2] += a2; earned[n2] += a2; emit Credited(n2, msg.sender, a2, 2); }
        totalOwed += msg.value;
    }

    /// @notice The caller's whole balance to the caller (at least `minClaim` unless emergency mode is on).
    function claim() external nonReentrant { _payout(msg.sender, msg.sender, true); }

    /// @notice The caller's whole balance to `to`, with no minimum: the caller asks for it explicitly and pays its
    ///         own gas. The way out for an account that can't receive ETH or that holds less than `minClaim`.
    function withdrawTo(address to) external nonReentrant {
        require(to != address(0) && to != address(this), "bad to");
        emit ClaimedTo(msg.sender, to, _payout(msg.sender, to, false));
    }

    /// @notice Pays `account`'s whole balance to `to`, authorised by the account's EIP-712 Claim signature (relayed by
    ///         anyone). An EOA signs with its key (low s, v 27/28); a contract account is asked through ERC-1271 with
    ///         the same 65-byte signature (r, s, v).
    function claimTo(address account, address to, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external nonReentrant {
        require(block.timestamp <= deadline, "expired");
        require(to != address(0) && to != address(this), "bad to");
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR(), keccak256(abi.encode(CLAIM_TYPEHASH, account, to, nonces[account]++, deadline))));
        require(_validSig(account, digest, v, r, s), "bad signature");
        emit ClaimedTo(account, to, _payout(account, to, true));
    }

    /// @dev ecrecover first (EOAs and EIP-7702 wallets); for a contract account that is not the signer, ERC-1271.
    ///      The staticcall result is checked (success, 32 bytes, magic value).
    function _validSig(address account, bytes32 digest, uint8 v, bytes32 r, bytes32 s) private view returns (bool) {
        if (account == address(0)) return false;
        if (uint256(s) <= HALF_N && (v == 27 || v == 28)) {
            address signer = ecrecover(digest, v, r, s);
            if (signer != address(0) && signer == account) return true;
        }
        if (account.code.length == 0) return false;
        (bool ok, bytes memory ret) = account.staticcall(abi.encodeWithSelector(ERC1271_OK, digest, abi.encodePacked(r, s, v)));
        return ok && ret.length == 32 && bytes4(abi.decode(ret, (bytes32))) == ERC1271_OK;
    }

    function _payout(address account, address to, bool withMin) private returns (uint256 amt) {
        amt = balanceOf[account];
        require(amt > 0, "nothing to claim");
        require(!withMin || emergency || amt >= minClaim, "below minimum");
        balanceOf[account] = 0;
        totalOwed -= amt;
        (bool ok, ) = to.call{value: amt}("");
        require(ok, "send failed");
        emit Claimed(account, amt);
    }

    // ---- owner (timelock) / guardian
    /// @notice Turn on: owner or guardian (it only helps referrers). Turn off: owner only.
    function setEmergency(bool on) external onlyOwnerOrGuardian {
        if (!on) require(msg.sender == owner, "not owner");
        emergency = on; emit Emergency(on);
    }

    /// @notice Minimum of claim / claimTo (capped at MAX_MIN_CLAIM). It never locks a balance: withdrawTo ignores it.
    function setMinClaim(uint256 v) external onlyOwner { require(v <= MAX_MIN_CLAIM, "min too high"); minClaim = v; emit MinClaim(v); }

    /// @notice Only the ETH that belongs to nobody (balance − what is owed).
    function sweepExcess(address to) external onlyOwner nonReentrant {
        require(to != address(0), "bad to");
        uint256 extra = address(this).balance - totalOwed;
        require(extra > 0, "no excess");
        (bool ok, ) = to.call{value: extra}("");
        require(ok, "send failed");
        emit Swept(to, extra);
    }

    receive() external payable { revert("use pay()"); }
}
