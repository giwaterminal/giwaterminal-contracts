// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Two-step ownership (like Ownable2Step) plus a "guardian" that can only DE-ESCALATE
/// @notice On mainnet the `owner` of each contract is a timelock (every change waits for the delay and is visible
///         on-chain before it applies). The `guardian` (cold wallet / Safe, WITHOUT timelock) can only do things that
///         protect users and never take anything from them (e.g. remove a keeper or enable withdrawals with no minimum).
/// @dev - transferOwnership only proposes; the new owner has to call acceptOwnership (ownership can't be lost to a
///        typo). There is no renounceOwnership: the contracts always keep an owner.
///      - The guardian is appointed by the owner (that is, through the timelock).
///      - Zero addresses are never accepted as a value: cancelling a proposal and removing the guardian have their own
///        explicit functions (cancelOwnershipTransfer, removeGuardian).
abstract contract GiwaOwned {
    address public owner;
    address public pendingOwner;
    address public guardian;

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event GuardianChanged(address indexed previousGuardian, address indexed newGuardian);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier onlyOwnerOrGuardian() { require(msg.sender == owner || (msg.sender == guardian && guardian != address(0)), "not owner/guardian"); _; }

    /// @param owner_ the owner (on mainnet: a timelock)
    /// @param guardian_ the guardian, or address(0) to start without one
    constructor(address owner_, address guardian_) {
        require(owner_ != address(0), "zero owner");
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        if (guardian_ != address(0)) { guardian = guardian_; emit GuardianChanged(address(0), guardian_); }
    }

    /// @notice Proposes a new owner. Nothing changes until the proposed address calls acceptOwnership.
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero owner");
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Withdraws a pending ownership proposal.
    function cancelOwnershipTransfer() external onlyOwner {
        pendingOwner = address(0);
        emit OwnershipTransferStarted(owner, address(0));
    }

    function acceptOwnership() external {
        require(msg.sender == pendingOwner && msg.sender != address(0), "not pending owner");
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Appoints (or replaces) the guardian. Use removeGuardian to leave the contract without one.
    function setGuardian(address g) external onlyOwner {
        require(g != address(0), "zero guardian");
        emit GuardianChanged(guardian, g);
        guardian = g;
    }

    /// @notice Leaves the contract without a guardian: the owner, or the guardian itself (it can always step down).
    function removeGuardian() external onlyOwnerOrGuardian {
        emit GuardianChanged(guardian, address(0));
        guardian = address(0);
    }
}
