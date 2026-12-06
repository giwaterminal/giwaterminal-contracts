// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./GiwaOwned.sol";

/// @title GIWA Terminal — referral fee vault
/// @notice Holds the referral share of every trade fee until each referrer claims it (claim, or claimTo with an
///         EIP-712 "GIWA Terminal Rewards" v1 signature).
///         - Deposits can NOT be paused: pay() can never be switched off, so the referrers' share can never be
///           diverted to the treasury by an owner decision.
///         - Two-step ownership and, on mainnet, the owner is a GiwaTimelock. The guardian (no timelock) can only
///           TURN ON emergency mode (withdrawals with no minimum); turning it off goes through the owner.
/// @dev Nobody can take someone else's money, not even the owner. The owner can only: emergency mode, the minimum
///      withdrawal (capped at 0.01 ETH), rescue ETH that belongs to nobody (force-sent) and transfer ownership.
///      pay() stays open to anyone: crediting a referrer requires sending real ETH that becomes theirs (a donation;
///      it only inflates their "earned" stat). It is not limited to the router / delegate because the Delegate
///      (EIP-7702) pays from each user's own address.
contract GiwaRefVault is GiwaOwned {
    /// @notice Contract generation (the name carries no version).
    string public constant VERSION = "2.0.0";
    uint256 public constant MAX_MIN_CLAIM = 0.01 ether;
    uint256 public constant N1_BPS = 2500;
    uint256 public constant N2_BPS = 300;

    uint256 public minClaim;
    bool public emergency;
    uint256 public totalOwed;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) public earned;
    mapping(address => uint256) public nonces;
    uint256 private lock = 1;
    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant CLAIM_TYPEHASH = keccak256("Claim(address account,address to,uint256 nonce,uint256 deadline)");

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
        DOMAIN_SEPARATOR = keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("GIWA Terminal Rewards"), keccak256("1"), block.chainid, address(this)));
    }

    /// @notice The referral share of a trade's fee. n2 = 0 when the direct referrer has no referrer of their own.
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

    function claim() external nonReentrant { _payout(msg.sender, msg.sender); }

    function claimTo(address account, address to, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external nonReentrant {
        require(block.timestamp <= deadline, "expired");
        require(to != address(0), "bad to");
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "bad signature");
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, keccak256(abi.encode(CLAIM_TYPEHASH, account, to, nonces[account]++, deadline))));
        address signer = ecrecover(digest, v, r, s);
        require(signer != address(0) && signer == account, "bad signature");
        emit ClaimedTo(account, to, _payout(account, to));
    }

    function _payout(address account, address to) private returns (uint256 amt) {
        amt = balanceOf[account];
        require(amt > 0, "nothing to claim");
        require(emergency || amt >= minClaim, "below minimum");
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
