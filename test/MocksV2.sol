// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Mocks para las pruebas unitarias del router v2 y las órdenes v2 (sin fork).

contract MTok2 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function transfer(address to, uint256 v) external returns (bool) { balanceOf[msg.sender] -= v; balanceOf[to] += v; return true; }
    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= v;
        balanceOf[f] -= v; balanceOf[to] += v; return true;
    }
}
/// WETH9 de verdad usa transfer (2300 de gas) al retirar: igual aquí.
contract MWeth2 is MTok2 {
    function deposit() external payable { balanceOf[msg.sender] += msg.value; }
    function withdraw(uint256 v) external { balanceOf[msg.sender] -= v; payable(msg.sender).transfer(v); }
}

interface ICb { function uniswapV3SwapCallback(int256, int256, bytes calldata) external; }

/// Pool "V3": precio fijo (1 token0 = num/den token1). modo 0 honesto, 1 llena parcial (pct%), 2 pide `pedir`,
/// 3 llama al callback dos veces. Exige cobrar lo que pidió (como un pool real).
contract PoolV3Mock {
    address public token0; address public token1;
    uint256 public num; uint256 public den; uint8 public modo; uint256 public pct; uint256 public pedir;
    constructor(address a, address b, uint256 _num, uint256 _den) { token0 = a; token1 = b; num = _num; den = _den; }
    function config(uint8 m, uint256 p, uint256 x) external { modo = m; pct = p; pedir = x; }
    function swap(address recipient, bool zeroForOne, int256 amt, uint160, bytes calldata) external returns (int256 a0, int256 a1) {
        uint256 inAmt = uint256(amt);
        if (modo == 1) inAmt = inAmt * pct / 100;
        uint256 pide = modo == 2 ? pedir : inAmt;
        uint256 out = zeroForOne ? inAmt * num / den : inAmt * den / num;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        MTok2(tout).transfer(recipient, out);
        (a0, a1) = zeroForOne ? (int256(pide), -int256(out)) : (-int256(out), int256(pide));
        uint256 b = MTok2(tin).balanceOf(address(this));
        ICb(msg.sender).uniswapV3SwapCallback(a0, a1, "");
        if (modo == 3) ICb(msg.sender).uniswapV3SwapCallback(a0, a1, "");
        require(MTok2(tin).balanceOf(address(this)) >= b + pide, "IIA");
    }
}

/// Pool que revierte con 32 bytes cualquiera (el v1 lo tomaba como cotización válida).
contract PoolMentiroso {
    address public token0; address public token1;
    constructor(address a, address b) { token0 = a; token1 = b; }
    function swap(address, bool, int256, uint160, bytes calldata) external pure returns (int256, int256) {
        assembly { mstore(0, 123456789) revert(0, 32) }
    }
}

/// Par V2 estilo Uniswap con fee configurable (en bps) y chequeo K.
contract PairV2Mock {
    address public token0; address public token1; uint256 public feeBps;
    uint112 r0; uint112 r1;
    constructor(address a, address b, uint256 f) { token0 = a; token1 = b; feeBps = f; }
    function sync() external { r0 = uint112(MTok2(token0).balanceOf(address(this))); r1 = uint112(MTok2(token1).balanceOf(address(this))); }
    function getReserves() external view returns (uint112, uint112, uint32) { return (r0, r1, 0); }
    function swap(uint256 o0, uint256 o1, address to, bytes calldata) external {
        require(o0 > 0 || o1 > 0, "out");
        if (o0 > 0) MTok2(token0).transfer(to, o0);
        if (o1 > 0) MTok2(token1).transfer(to, o1);
        uint256 b0 = MTok2(token0).balanceOf(address(this)); uint256 b1 = MTok2(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - o0 ? b0 - (r0 - o0) : 0; uint256 in1 = b1 > r1 - o1 ? b1 - (r1 - o1) : 0;
        require(in0 > 0 || in1 > 0, "in");
        uint256 a0 = b0 * 10000 - in0 * feeBps; uint256 a1 = b1 * 10000 - in1 * feeBps;
        require(a0 * a1 >= uint256(r0) * r1 * 1e8, "K");
        r0 = uint112(b0); r1 = uint112(b1);
    }
}
