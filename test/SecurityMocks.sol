// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "./MocksOrders.sol";

// Mocks de la auditoría independiente 2026-11-04 (PoC). Nada de esto se despliega.

/// Reparto de un airdrop / vesting que CUALQUIERA puede reclamar a nombre del beneficiario (como un MerkleDistributor
/// `claim(index, account, amount, proof)` o el `release()` de un VestingWallet de OpenZeppelin): los tokens van a `a`.
contract RepartoAbierto {
    MTok2 public t; mapping(address => uint256) public asignado;
    constructor(MTok2 _t) { t = _t; }
    function asignar(address a, uint256 v) external { asignado[a] += v; t.mint(address(this), v); }
    function claim(address a) external { uint256 v = asignado[a]; asignado[a] = 0; t.transfer(a, v); }
}

/// Depósito en ETH que cualquiera puede devolver a su dueño cuando venció (igual que `GiwaOrders.cancel(id)`:
/// `require(msg.sender == o.owner || block.timestamp > o.expiry)` → el ETH vuelve a o.owner).
contract DepositoVencible {
    struct D { address owner; uint256 eth; uint40 expiry; }
    D[] public ds;
    function depositar(uint40 expiry) external payable returns (uint256 id) { id = ds.length; ds.push(D(msg.sender, msg.value, expiry)); }
    function cancel(uint256 id) external {
        D storage d = ds[id];
        require(msg.sender == d.owner || block.timestamp > d.expiry, "not yours");
        uint256 v = d.eth; d.eth = 0;
        (bool ok, ) = d.owner.call{value: v}(""); require(ok);
    }
}

/// Curva con tope de compra POR DIRECCIÓN (acumulado): muchos launchpads lo tienen en las primeras fases.
contract CurvaTope {
    MTok2 public t; uint256 public precio; uint256 public tope; mapping(address => uint256) public comprado;
    constructor(MTok2 _t, uint256 _precio, uint256 _tope) { t = _t; precio = _precio; tope = _tope; }
    function buy() external payable {
        comprado[msg.sender] += msg.value;
        require(comprado[msg.sender] <= tope, "cap per wallet");
        t.mint(msg.sender, (msg.value * precio) / 1e18);
    }
    function sell(uint256 amt) external { t.transferFrom(msg.sender, address(this), amt); payable(msg.sender).transfer((amt * 1e18) / precio); }
    receive() external payable {}
}

/// "Token" cuyo balanceOf devuelve lo que se le diga: sirve de `asset` del patch para escribir cualquier palabra.
contract SaldoFalso {
    uint256 public valor;
    function set(uint256 v) external { valor = v; }
    function balanceOf(address) external view returns (uint256) { return valor; }
}

/// Atacante con un approve persistente del ejecutor: en cuanto se le llama, se lleva lo que el ejecutor tenga.
contract Ladron {
    function robar(address token, address ex) external {
        uint256 b = MTok2(token).balanceOf(ex);
        MTok2(token).transferFrom(ex, address(this), b);
    }
}
