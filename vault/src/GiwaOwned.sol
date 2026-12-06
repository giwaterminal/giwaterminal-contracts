// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Propiedad en dos pasos (como Ownable2Step) + un "guardián" que sólo puede DESESCALAR
/// @notice En mainnet el `owner` de cada contrato es un GiwaTimelock (cada cambio espera el retraso y queda a la vista
///         on-chain antes de aplicarse). El `guardian` (la wallet fría / Safe, SIN timelock) sólo puede hacer cosas que
///         protegen a los usuarios y nunca les quitan nada (p. ej. sacar a un keeper o activar retiros sin mínimo).
/// @dev - transferOwnership sólo propone; el nuevo dueño tiene que llamar acceptOwnership (no se puede perder la
///        propiedad por un error de tipeo). No hay renounceOwnership.
///      - El guardián lo nombra el dueño (o sea, pasando por el timelock).
abstract contract GiwaOwned {
    address public owner;
    address public pendingOwner;
    address public guardian;

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event GuardianChanged(address indexed previousGuardian, address indexed newGuardian);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier onlyOwnerOrGuardian() { require(msg.sender == owner || (msg.sender == guardian && guardian != address(0)), "not owner/guardian"); _; }

    constructor(address owner_, address guardian_) {
        require(owner_ != address(0), "zero owner");
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        if (guardian_ != address(0)) { guardian = guardian_; emit GuardianChanged(address(0), guardian_); }
    }

    /// @notice Propone un dueño nuevo (address(0) cancela la propuesta). No cambia nada hasta acceptOwnership.
    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner && msg.sender != address(0), "not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice address(0) = sin guardián.
    function setGuardian(address g) external onlyOwner { emit GuardianChanged(guardian, g); guardian = g; }
}
