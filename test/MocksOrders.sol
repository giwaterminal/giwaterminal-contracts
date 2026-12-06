// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./MocksV3.sol";
import "../src/GiwaDelegate.sol";

// Mocks para las órdenes 24/7 (GiwaDelegate.executeOrder + GiwaExecutor), sin fork.

/// Curva estilo Gamapad/Gord: compra quien llama (los tokens van a msg.sender) y la venta le paga a msg.sender con
/// `transfer` (2300 de gas, como muchas curvas). `precio` = tokens por ETH (1e18). `devolver` = % del ETH que devuelve
/// en la compra (como una curva que se llena antes y devuelve el resto).
contract CurvaMsgSender {
    MTok2 public t; uint256 public precio; uint256 public devolver;
    constructor(MTok2 _t, uint256 _precio) { t = _t; precio = _precio; }
    function setPrecio(uint256 p) external { precio = p; }
    function setDevolver(uint256 pct) external { devolver = pct; }
    function buy() external payable {
        uint256 usa = msg.value - (msg.value * devolver) / 100;
        t.mint(address(this), (usa * precio) / 1e18);
        t.transfer(msg.sender, (usa * precio) / 1e18);
        if (msg.value > usa) payable(msg.sender).transfer(msg.value - usa);
    }
    function sell(uint256 amt) external {
        uint256 antes = t.balanceOf(address(this));
        t.transferFrom(msg.sender, address(this), amt);
        uint256 llego = t.balanceOf(address(this)) - antes;    // mide lo que llegó (tokens con tax)
        payable(msg.sender).transfer((llego * 1e18) / precio);
    }
    receive() external payable {}
}

/// ERC-20 completo con tax (transfer y transferFrom cobran `taxBps`).
contract TaxTok2 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public taxBps; address public sumidero = address(0x7A7A);
    constructor(uint256 b) { taxBps = b; }
    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function _mover(address f, address to, uint256 v) internal {
        balanceOf[f] -= v;
        uint256 tax = (v * taxBps) / 10000;
        balanceOf[sumidero] += tax; balanceOf[to] += v - tax;
    }
    function transfer(address to, uint256 v) external returns (bool) { _mover(msg.sender, to, v); return true; }
    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= v;
        _mover(f, to, v); return true;
    }
}

/// Curva de un token con tax: compra (tokens a msg.sender, con tax) y venta (transferFrom, mide lo que llegó).
contract CurvaTax {
    TaxTok2 public t; uint256 public precio;
    constructor(TaxTok2 _t, uint256 _precio) { t = _t; precio = _precio; }
    function buy() external payable { uint256 n = (msg.value * precio) / 1e18; t.mint(address(this), n); t.transfer(msg.sender, n); }
    function sell(uint256 amt) external {
        uint256 antes = t.balanceOf(address(this));
        t.transferFrom(msg.sender, address(this), amt);
        payable(msg.sender).transfer(((t.balanceOf(address(this)) - antes) * 1e18) / precio);
    }
    receive() external payable {}
}

/// Curva que cotiza en otro token (quote): compra con `transferFrom` del quote, vende y paga en quote.
contract CurvaQuote {
    MTok2 public q; MTok2 public t; uint256 public precio;   // tokens por quote (1e18)
    constructor(MTok2 _q, MTok2 _t, uint256 _precio) { q = _q; t = _t; precio = _precio; }
    function buy(uint256 quoteIn) external { q.transferFrom(msg.sender, address(this), quoteIn); t.mint(msg.sender, (quoteIn * precio) / 1e18); }
}

/// Launchpad malicioso: se queda con el ETH y no da nada, o se lleva los tokens, o intenta reentrar.
contract PadMalo {
    address public objetivo; bytes public datos; bool public intento; bool public exito;
    function setReentrada(address o, bytes calldata d) external { objetivo = o; datos = d; }
    function comer() external payable {}                                              // se queda con el ETH
    function reentrar() external payable {
        (bool ok, bytes memory r) = objetivo.call(datos);
        if (!ok) assembly { revert(add(r, 32), mload(r)) }
    }
    function reentrarSuave() external payable { intento = true; (exito, ) = objetivo.call(datos); }
    receive() external payable {}
}

/// Token cuyo transfer llama a un hook una vez (para probar la ventana entre transfer y run); el fallo del hook no revierte.
contract TokHook2 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public hook; bytes public hookData; bool public hookOk; bool public hookCorrio;
    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function setHook(address h, bytes calldata d) external { hook = h; hookData = d; }
    function transfer(address to, uint256 v) external returns (bool) {
        balanceOf[msg.sender] -= v; balanceOf[to] += v;
        if (hook != address(0) && !hookCorrio) { hookCorrio = true; (hookOk, ) = hook.call(hookData); }
        return true;
    }
    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= v;
        balanceOf[f] -= v; balanceOf[to] += v; return true;
    }
}

/// Token "raro": transfer/approve sin valor de retorno (estilo USDT) y approve(x, 0) revierte (el reseteo de approvals no rompe nada).
contract TokRaro {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function approve(address s, uint256 v) external { require(v != 0, "no zero approve"); allowance[msg.sender][s] = v; }
    function transfer(address to, uint256 v) external { balanceOf[msg.sender] -= v; balanceOf[to] += v; }
    function transferFrom(address f, address to, uint256 v) external {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= v;
        balanceOf[f] -= v; balanceOf[to] += v;
    }
}
/// Curva para TokRaro (sin valores de retorno).
contract CurvaRara {
    TokRaro public t; uint256 public precio;
    constructor(TokRaro _t, uint256 _precio) { t = _t; precio = _precio; }
    function buy() external payable { t.mint(msg.sender, (msg.value * precio) / 1e18); }
    function sell(uint256 amt) external { t.transferFrom(msg.sender, address(this), amt); payable(msg.sender).transfer((amt * 1e18) / precio); }
    receive() external payable {}
}

/// Keeper que es un contrato: puede ejecutar varias órdenes en una tx, y opcionalmente reentrar al cobrar el gas.
contract KeeperContrato {
    address public wallet; bytes public reentrada; bool public reentrar;
    function setReentrada(address w, bytes calldata d) external { wallet = w; reentrada = d; reentrar = true; }
    function llamar(address w, bytes calldata d) external {
        (bool ok, bytes memory r) = w.call(d);
        if (!ok) assembly { revert(add(r, 32), mload(r)) }
    }
    function dos(address w, bytes calldata a, bytes calldata b) external {
        (bool ok, bytes memory r) = w.call(a);
        if (!ok) assembly { revert(add(r, 32), mload(r)) }
        (ok, r) = w.call(b);
        if (!ok) assembly { revert(add(r, 32), mload(r)) }
    }
    receive() external payable {
        if (reentrar) {
            reentrar = false;
            (bool ok, bytes memory r) = wallet.call(reentrada);
            if (!ok) assembly { revert(add(r, 32), mload(r)) }
        }
    }
}

/// Código delegado "imitación": una wallet delegada a esto intenta usar el ejecutor (no es GiwaDelegate).
contract DelegateFalso {
    function usar(address ex, GiwaExecutor.Step[] calldata steps, address token) external payable {
        GiwaExecutor(payable(ex)).run{value: msg.value}(steps, token, new address[](0));
    }
    receive() external payable {}
}

interface ITokM { function mint(address, uint256) external; function transfer(address, uint256) external returns (bool); function transferFrom(address, address, uint256) external returns (bool); function balanceOf(address) external view returns (uint256); }
/// Curva genérica (cualquier token con mint/transfer/transferFrom que devuelven bool): compra a msg.sender, venta mide lo que llegó.
contract CurvaGen {
    ITokM public t; uint256 public precio;
    constructor(address _t, uint256 _precio) { t = ITokM(_t); precio = _precio; }
    function buy() external payable { t.mint(msg.sender, (msg.value * precio) / 1e18); }
    function sell(uint256 amt) external {
        uint256 antes = t.balanceOf(address(this));
        t.transferFrom(msg.sender, address(this), amt);
        payable(msg.sender).transfer(((t.balanceOf(address(this)) - antes) * 1e18) / precio);
    }
    receive() external payable {}
}
