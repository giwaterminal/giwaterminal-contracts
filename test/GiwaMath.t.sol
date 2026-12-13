// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/lib/GiwaMath.sol";
import "./GiwaTickMath.sol";

contract MathExt {
    function sqrtAt(int24 t) external pure returns (uint160) { return GiwaTickMath.sqrtRatioAtTick(t); }
    function mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) { return GiwaMath.mulDiv(a, b, d); }
}

/// forge test --match-contract GiwaMathTest
contract GiwaMathTest is Test {
    MathExt m = new MathExt();

    function test_extremos_conocidos() public view {
        assertEq(m.sqrtAt(0), 79228162514264337593543950336);                                   // 2^96
        assertEq(m.sqrtAt(-887272), 4295128739);                                                // MIN_SQRT_RATIO
        assertEq(m.sqrtAt(887272), 1461446703485210103287273052203988822378723970342);          // MAX_SQRT_RATIO
    }
    function test_fuera_de_rango() public {
        vm.expectRevert(bytes("tick")); m.sqrtAt(887273);
        vm.expectRevert(bytes("tick")); m.sqrtAt(-887273);
    }
    /// Cada constante de la tabla: sqrt(p(t+1)) / sqrt(p(t)) = sqrt(1.0001) ≈ 1.00004999875 (fuzz sobre todos los bits).
    function testFuzz_razon_entre_ticks(int24 t) public view {
        t = int24(bound(int256(t), -887272, 887271));
        uint256 a = m.sqrtAt(t); uint256 b = m.sqrtAt(t + 1);
        assertGt(b, a);
        if (a > 1e12) {                                                                         // con precisión suficiente
            uint256 razon = GiwaMath.mulDiv(b, 1e18, a);                                         // 1e18 · sqrt(1.0001)
            assertApproxEqAbs(razon, 1000049998750062496, 1e7);
        }
    }
    /// Cada bit de la tabla por separado: t = 2^i (y su negativo) contra t − 1.
    function test_cada_constante() public view {
        for (uint256 i; i < 20; i++) {
            int24 t = int24(int256(1 << i));
            for (int24 s = -1; s <= 1; s += 2) {
                int24 x = t * s; int24 y = x - 1;
                uint256 a = m.sqrtAt(y); uint256 b = m.sqrtAt(x);
                if (a > 1e12) assertApproxEqAbs(GiwaMath.mulDiv(b, 1e18, a), 1000049998750062496, 1e7);
                else assertGt(b, a);
            }
        }
    }
    /// Simetría: tick y −tick son inversos (sqrt(p)·sqrt(1/p) = 2^192).
    function testFuzz_simetria(int24 t) public view {
        t = int24(bound(int256(t), 0, 400000));
        uint256 a = m.sqrtAt(t); uint256 b = m.sqrtAt(-t);
        uint256 prod = GiwaMath.mulDiv(a, b, 1 << 96);
        assertApproxEqRel(prod, 1 << 96, 1e8);                                                  // 1e-10 relativo
    }
    function testFuzz_mulDiv_sin_desborde(uint128 a, uint128 b, uint128 d) public view {
        vm.assume(d > 0);
        assertEq(m.mulDiv(a, b, d), (uint256(a) * b) / d);
    }
    function test_mulDiv_desborde_revierte() public {
        vm.expectRevert(bytes("mulDiv overflow")); m.mulDiv(1 << 255, 6, 3);
        vm.expectRevert(bytes("div0")); m.mulDiv(1, 1, 0);
    }
    function test_mulDiv_512() public view {
        uint256 max = type(uint256).max;
        assertEq(m.mulDiv(max, max, max), max);
        assertEq(m.mulDiv(max, max - 1, max), max - 1);
        assertEq(m.mulDiv(1 << 255, 2, 4), 1 << 254);
        assertEq(m.mulDiv(1 << 200, 1 << 200, 1 << 150), 1 << 250);
    }
    function test_quoteAtTick_ida_y_vuelta() public pure {
        address a = address(0x1000); address b = address(0x2000);                             // a < b → a es token0
        uint256 out = GiwaTickMath.quoteAtTick(69082, 1e18, a, b);                                  // 1.0001^69082 ≈ 1000
        assertApproxEqRel(out, 1000e18, 1e14);
        uint256 vuelta = GiwaTickMath.quoteAtTick(69082, out, b, a);
        assertApproxEqRel(vuelta, 1e18, 1e12);
        assertApproxEqRel(GiwaTickMath.quoteAtTick(0, 5e18, a, b), 5e18, 1);
        // rama Q128 (sqrtPrice > 2^128): tick alto
        uint256 grande = GiwaTickMath.quoteAtTick(800000, 1, a, b);
        assertGt(grande, 0);
    }
}
