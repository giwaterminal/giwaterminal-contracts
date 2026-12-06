// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Two-step ownership (like Ownable2Step) plus a "guardian" that can only DE-ESCALATE
/// @notice On mainnet the `owner` of each contract is a GiwaTimelock (every change waits for the delay and is visible
///         on-chain before it applies). The `guardian` (cold wallet / Safe, WITHOUT timelock) can only do things that
///         protect users and never take anything from them (e.g. remove a keeper or enable withdrawals with no minimum).
/// @dev - transferOwnership only proposes; the new owner has to call acceptOwnership (ownership can't be lost to a
///        typo). There is no renounceOwnership.
///      - The guardian is appointed by the owner (that is, through the timelock).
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

    /// @notice Proposes a new owner (address(0) cancels the proposal). Nothing changes until acceptOwnership.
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

    /// @notice address(0) = no guardian.
    function setGuardian(address g) external onlyOwner { emit GuardianChanged(guardian, g); guardian = g; }
}
