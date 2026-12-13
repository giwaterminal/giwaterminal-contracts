// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title Math for price checks (512-bit mulDiv)
/// @dev Own implementation of a public algorithm (R. Bloemen's mulDiv). Checked in test/GiwaMath.t.sol (fuzz against
///      plain arithmetic, 512-bit cases, overflow and division by zero).
library GiwaMath {
    /// @notice floor(a·b / d) without overflowing the intermediate product. Reverts if d == 0 or the result does not fit.
    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        unchecked {
            uint256 prod0;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                require(d > 0, "div0");
                assembly { result := div(prod0, d) }
                return result;
            }
            require(d > prod1, "mulDiv overflow");
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }
            uint256 twos = (0 - d) & d;
            assembly {
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * d) ^ 2;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            result = prod0 * inv;
        }
    }
}
