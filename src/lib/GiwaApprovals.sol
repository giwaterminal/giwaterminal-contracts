// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Recognises calls that grant a spending permission and builds the call that takes it back
/// @dev Used by GiwaExecutor (the keeper's steps) and GiwaDelegate.executeOrderDirect (the signed calls) to leave no
///      permission behind after an order. Recognised, with any calldata length that holds the arguments:
///      - ERC-20 approve(spender, x) and increaseAllowance(spender, x)  → approve(spender, 0)
///      - ERC-721 / ERC-1155 setApprovalForAll(operator, x)             → setApprovalForAll(operator, false)
///      - Permit2 approve(token, spender, amount, expiration)           → approve(token, spender, 0, 0) (expires now)
///      Arguments are read from the calldata exactly as it is sent (after any patch).
library GiwaApprovals {
    bytes4 internal constant APPROVE = 0x095ea7b3;
    bytes4 internal constant INCREASE_ALLOWANCE = 0x39509351;
    bytes4 internal constant SET_APPROVAL_FOR_ALL = 0xa22cb465;
    bytes4 internal constant PERMIT2_APPROVE = 0x87517c45;

    /// @param d the calldata of a call
    /// @return reset the calldata that revokes what `d` granted (empty if `d` grants nothing recognised)
    /// @return erc20 true if `d` is an ERC-20 approve / increaseAllowance (its target is an ERC-20 token)
    function revokeCall(bytes memory d) internal pure returns (bytes memory reset, bool erc20) {
        if (d.length < 68) return (reset, false);
        bytes4 sel = bytes4(d);
        uint256 a;
        assembly { a := mload(add(d, 36)) }
        if (sel == APPROVE || sel == INCREASE_ALLOWANCE) return (abi.encodeWithSelector(APPROVE, address(uint160(a)), uint256(0)), true);
        if (sel == SET_APPROVAL_FOR_ALL) return (abi.encodeWithSelector(SET_APPROVAL_FOR_ALL, address(uint160(a)), false), false);
        if (sel == PERMIT2_APPROVE && d.length >= 132) {
            uint256 b;
            assembly { b := mload(add(d, 68)) }
            return (abi.encodeWithSelector(PERMIT2_APPROVE, address(uint160(a)), address(uint160(b)), uint160(0), uint48(0)), false);
        }
        return (reset, false);
    }
}
