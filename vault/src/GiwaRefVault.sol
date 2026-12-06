// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./GiwaOwned.sol";

/// @title GIWA Terminal — bóveda de comisiones de referidos (v2, mainnet)
/// @notice Igual que GiwaRefVault (mismo reparto, mismos retiros claim/claimTo con la MISMA firma EIP-712 "GIWA Terminal
///         Rewards" v1), con estos cambios:
///         - SIN pausa de depósitos: pay() nunca se puede apagar, así la parte de los referidos no se desvía a la
///           tesorería por una decisión del dueño (en v1, con la bóveda pausada, el 25–28% del fee iba a la tesorería
///           sin ningún evento).
///         - Propiedad en dos pasos y, en mainnet, el dueño es un GiwaTimelock. El guardián (sin timelock) sólo puede
///           ACTIVAR el modo emergencia (retiros sin mínimo); apagarlo pasa por el dueño.
/// @dev Nadie puede sacar el dinero de otro: ni el dueño. El dueño sólo puede: modo emergencia, mínimo de retiro (tope
///      0.01 ETH), rescatar ETH que no es de nadie (enviado por la fuerza) y pasar la propiedad.
///      pay() sigue abierto a cualquiera: acreditar a un referidor exige mandar ETH de verdad que pasa a ser suyo (es una
///      donación; sólo infla su estadística "earned"). No se limita a router/órdenes porque el Delegate (EIP-7702) paga
///      desde la dirección de cada usuario.
contract GiwaRefVault is GiwaOwned {
    /// @notice Contract generation (the name carries no version). Testnet 91342: GiwaRefVaultV2 0xf7597672Cb793986D1640E46b0780867170DbC22.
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

    /// @notice La parte de referidos del fee de un trade. n2 = 0 si el referidor directo no tiene referidor.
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

    function claim() external nonReentrant { _pagar(msg.sender, msg.sender); }

    function claimTo(address account, address to, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external nonReentrant {
        require(block.timestamp <= deadline, "expired");
        require(to != address(0), "bad to");
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "bad signature");
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, keccak256(abi.encode(CLAIM_TYPEHASH, account, to, nonces[account]++, deadline))));
        address firmante = ecrecover(digest, v, r, s);
        require(firmante != address(0) && firmante == account, "bad signature");
        emit ClaimedTo(account, to, _pagar(account, to));
    }

    function _pagar(address account, address to) private returns (uint256 amt) {
        amt = balanceOf[account];
        require(amt > 0, "nothing to claim");
        require(emergency || amt >= minClaim, "below minimum");
        balanceOf[account] = 0;
        totalOwed -= amt;
        (bool ok, ) = to.call{value: amt}("");
        require(ok, "send failed");
        emit Claimed(account, amt);
    }

    // ---- dueño (timelock) / guardián
    /// @notice Encender: dueño o guardián (sólo ayuda a los referidores). Apagar: sólo el dueño.
    function setEmergency(bool on) external onlyOwnerOrGuardian {
        if (!on) require(msg.sender == owner, "not owner");
        emergency = on; emit Emergency(on);
    }
    function setMinClaim(uint256 v) external onlyOwner { require(v <= MAX_MIN_CLAIM, "min too high"); minClaim = v; emit MinClaim(v); }
    /// @notice Sólo el ETH que NO es de nadie (balance − lo que se debe).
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
