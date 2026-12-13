// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./MocksV2.sol";
import "../src/lib/GiwaMath.sol";
import "./GiwaTickMath.sol";

// Mocks para router / órdenes / bóveda / delegate (sin fork).

/// Fábrica V3 mínima: getPool(t0, t1, fee) como Uniswap.
contract V3FactoryMock {
    mapping(address => mapping(address => mapping(uint24 => address))) public getPool;
    function createPool(address a, address b, uint24 fee) external returns (PoolTwapMock p) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        p = new PoolTwapMock(t0, t1, fee);
        getPool[t0][t1][fee] = address(p); getPool[t1][t0][fee] = address(p);
    }
}

/// Pool "V3" cuyo swap paga al precio del tick spot (slot0) menos su fee, y cuyo observe() devuelve un TWAP fijado a mano:
/// `setTwap(tickMedio, historia)` = durante los últimos `historia` segundos el tick medio fue `tickMedio`
/// (observe con secondsAgo > historia revierte "OLD", como un pool real sin tanta historia).
/// modo 1: además de pagar, le regala `regalo` del token de entrada al que llama (para probar sobrantes).
contract PoolTwapMock {
    address public token0; address public token1; uint24 public fee; address public factory;
    int24 public spotTick; int24 public twapTick; uint32 public historia = 3600;
    uint8 public modo; uint256 public regalo;
    constructor(address a, address b, uint24 f) { token0 = a; token1 = b; fee = f; factory = msg.sender; }
    function setSpot(int24 t) external { spotTick = t; }
    function setTwap(int24 t, uint32 h) external { twapTick = t; historia = h; }
    function setTicks(int24 t) external { spotTick = t; twapTick = t; }
    function config(uint8 m, uint256 r) external { modo = m; regalo = r; }
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (GiwaTickMath.sqrtRatioAtTick(spotTick), spotTick, 0, 1, 1, 0, true);
    }
    function observations(uint256) external view returns (uint32, int56, uint160, bool) {
        return (uint32(block.timestamp) - historia, 0, 0, true);
    }
    function observe(uint32[] calldata ago) external view returns (int56[] memory tc, uint160[] memory spl) {
        tc = new int56[](ago.length); spl = new uint160[](ago.length);
        for (uint256 i; i < ago.length; i++) {
            require(ago[i] <= historia, "OLD");
            tc[i] = int56(twapTick) * int56(uint56(uint32(block.timestamp) - ago[i]));
        }
    }
    function swap(address recipient, bool zeroForOne, int256 amt, uint160, bytes calldata) external returns (int256 a0, int256 a1) {
        uint256 inAmt = uint256(amt);
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 out = GiwaTickMath.quoteAtTick(spotTick, inAmt * (1e6 - fee) / 1e6, tin, tout);
        MTok2(tout).transfer(recipient, out);
        if (modo == 1 && regalo > 0) MTok2(tin).transfer(recipient, regalo);
        (a0, a1) = zeroForOne ? (int256(inAmt), -int256(out)) : (-int256(out), int256(inAmt));
        uint256 b = MTok2(tin).balanceOf(address(this));
        ICb(msg.sender).uniswapV3SwapCallback(a0, a1, "");
        require(MTok2(tin).balanceOf(address(this)) >= b + inAmt, "IIA");
    }
}

/// Fábrica V2 mínima.
contract V2FactoryMock {
    mapping(address => mapping(address => address)) public getPair;
    function createPair(address a, address b, uint256 feeBps) external returns (PairTwapMock p) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        p = new PairTwapMock(t0, t1, feeBps);
        getPair[t0][t1] = address(p); getPair[t1][t0] = address(p);
    }
}

/// Par V2 estilo Uniswap con precio acumulado (price0/1CumulativeLast) y fee configurable.
/// `retenido0/1`: saldo que el par guarda FUERA de las reservas y no cuenta como entrada (como Joseon).
contract PairTwapMock {
    address public token0; address public token1; uint256 public feeBps; address public factory;
    uint112 r0; uint112 r1; uint32 tLast;
    uint256 public price0CumulativeLast; uint256 public price1CumulativeLast;
    uint256 public retenido0; uint256 public retenido1;
    constructor(address a, address b, uint256 f) { token0 = a; token1 = b; feeBps = f; factory = msg.sender; }
    function getReserves() external view returns (uint112, uint112, uint32) { return (r0, r1, tLast); }
    function setRetenido(uint256 a, uint256 b) external { retenido0 = a; retenido1 = b; }
    function _b0() private view returns (uint256) { return MTok2(token0).balanceOf(address(this)) - retenido0; }
    function _b1() private view returns (uint256) { return MTok2(token1).balanceOf(address(this)) - retenido1; }
    function _update(uint256 b0, uint256 b1) private {
        uint32 t = uint32(block.timestamp);
        unchecked {
            uint32 dt = t - tLast;
            if (dt > 0 && r0 != 0 && r1 != 0) {
                price0CumulativeLast += ((uint256(r1) << 112) / r0) * dt;
                price1CumulativeLast += ((uint256(r0) << 112) / r1) * dt;
            }
        }
        r0 = uint112(b0); r1 = uint112(b1); tLast = t;
    }
    function sync() external { _update(_b0(), _b1()); }
    function swap(uint256 o0, uint256 o1, address to, bytes calldata) external {
        require(o0 > 0 || o1 > 0, "out");
        if (o0 > 0) MTok2(token0).transfer(to, o0);
        if (o1 > 0) MTok2(token1).transfer(to, o1);
        uint256 b0 = _b0(); uint256 b1 = _b1();
        uint256 in0 = b0 > r0 - o0 ? b0 - (r0 - o0) : 0; uint256 in1 = b1 > r1 - o1 ? b1 - (r1 - o1) : 0;
        require(in0 > 0 || in1 > 0, "in");
        uint256 a0 = b0 * 10000 - in0 * feeBps; uint256 a1 = b1 * 10000 - in1 * feeBps;
        require(a0 * a1 >= uint256(r0) * r1 * 1e8, "K");
        _update(b0, b1);
    }
}

/// Bóveda que siempre rechaza (para probar RefSkipped).
contract VaultRechaza { function pay(address, address) external payable { revert("no"); } }

/// Wallet que no acepta ETH.
contract SinReceive {
    function llamar(address to, bytes calldata data) external payable returns (bytes memory) {
        (bool ok, bytes memory r) = to.call{value: msg.value}(data);
        if (!ok) assembly { revert(add(r, 32), mload(r)) }
        return r;
    }
}

/// Token con decimals() (las órdenes lo leen al crear la orden).
contract MTokD is MTok2 {
    uint8 public decimals;
    constructor(uint8 d) { decimals = d; }
}
