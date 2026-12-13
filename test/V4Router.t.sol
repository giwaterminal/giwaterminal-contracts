// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaV4Router.sol";
import "./MocksV2.sol";

interface IUnlockCb { function unlockCallback(bytes calldata data) external returns (bytes memory); }

/// PoolManager V4 mínimo: precio fijo (1 token0 = 2 token1, sin fee), contabilidad de deltas como el real
/// (unlock revierte si al salir del callback queda algo sin saldar), sync/settle/take.
contract PMMock {
    mapping(address => int256) public delta;
    uint256 public pendientes; bool public abierto; address syncd; uint256 reserva;

    receive() external payable {}

    function unlock(bytes calldata d) external virtual returns (bytes memory r) {
        require(!abierto, "locked"); abierto = true;
        r = IUnlockCb(msg.sender).unlockCallback(d);
        require(pendientes == 0, "not settled"); abierto = false;
    }

    function _acc(address c, int256 v) internal {
        int256 a = delta[c]; int256 n = a + v;
        if (a == 0 && n != 0) pendientes++; else if (a != 0 && n == 0) pendientes--;
        delta[c] = n;
    }

    function swap(GiwaV4Router.PoolKey memory k, GiwaV4Router.SwapParams memory p, bytes calldata) external returns (int256) {
        require(abierto, "locked"); require(p.amountSpecified < 0, "exact in");
        uint256 inA = uint256(-p.amountSpecified);
        uint256 out = p.zeroForOne ? inA * 2 : inA / 2;
        (int128 a0, int128 a1) = p.zeroForOne ? (-int128(int256(inA)), int128(int256(out))) : (int128(int256(out)), -int128(int256(inA)));
        _acc(k.currency0, a0); _acc(k.currency1, a1);
        return int256((uint256(int256(a0)) << 128) | uint256(uint128(a1)));
    }

    function sync(address c) external { syncd = c; reserva = c == address(0) ? 0 : MTok2(c).balanceOf(address(this)); }

    function settle() external payable returns (uint256 paid) {
        paid = syncd == address(0) ? msg.value : MTok2(syncd).balanceOf(address(this)) - reserva;
        _acc(syncd, int256(paid)); syncd = address(0);
    }

    function take(address c, address to, uint256 amt) external {
        _acc(c, -int256(amt));
        if (c == address(0)) { (bool ok,) = to.call{value: amt}(""); require(ok, "eth"); }
        else MTok2(c).transfer(to, amt);
    }
}

/// PoolManager no legítimo: igual al mock, pero puede (1) devolver al router datos distintos de los recibidos,
/// (2) llamar al callback dos veces, (3) no llamarlo nunca.
contract PMMalo is PMMock {
    // modo: 0 honesto, 1 forja, 2 dos veces, 3 sin callback, 4 callback honesto pero miente en lo que devuelve unlock
    bytes public forja; uint8 public modo;
    function config(uint8 m, bytes calldata f) external { modo = m; forja = f; }
    function unlock(bytes calldata d) external override returns (bytes memory r) {
        if (modo == 3) return abi.encode(uint256(0), uint256(0));
        require(!abierto, "locked"); abierto = true;
        bytes memory enviar = d;
        if (modo == 1) enviar = forja;
        r = IUnlockCb(msg.sender).unlockCallback(enviar);
        if (modo == 2) r = IUnlockCb(msg.sender).unlockCallback(d);
        if (modo == 4) r = abi.encode(uint256(1), uint256(0));
        require(pendientes == 0, "not settled"); abierto = false;
    }
}

/// GiwaV4Router (N-3): el callback sólo acepta los datos exactos que el router pasó a unlock, una vez, y sólo
/// durante su propio swap/quote. forge test --match-contract V4RouterTest
contract V4RouterTest is Test {
    GiwaV4Router r; PMMock pm; PMMalo malo; MTok2 a; MTok2 b; MTok2 c;
    address user = address(0xA11CE); address atacante = address(0xBAD);

    function setUp() public {
        r = new GiwaV4Router(); pm = new PMMock(); malo = new PMMalo();
        MTok2 x = new MTok2(); MTok2 y = new MTok2(); MTok2 z = new MTok2();
        // orden por dirección para que a < b < c (currency0 < currency1)
        (x, y) = address(x) < address(y) ? (x, y) : (y, x);
        (y, z) = address(y) < address(z) ? (y, z) : (z, y);
        (x, y) = address(x) < address(y) ? (x, y) : (y, x);
        a = x; b = y; c = z;
        address[2] memory pms = [address(pm), address(malo)];
        for (uint256 i; i < 2; i++) {
            a.mint(pms[i], 1e30); b.mint(pms[i], 1e30); c.mint(pms[i], 1e30);
            vm.deal(pms[i], 1000 ether);
        }
        a.mint(user, 1000e18); b.mint(user, 1000e18);
        vm.deal(user, 100 ether);
        vm.startPrank(user);
        a.approve(address(r), type(uint256).max); b.approve(address(r), type(uint256).max);   // aprobación amplia
        vm.stopPrank();
    }

    function _key(address c0, address c1) internal pure returns (GiwaV4Router.PoolKey memory) {
        return GiwaV4Router.PoolKey(c0, c1, 3000, 60, address(0));
    }
    function _hop(address c0, address c1, bool zf) internal pure returns (GiwaV4Router.Hop memory) {
        return GiwaV4Router.Hop(_key(c0, c1), zf, "");
    }
    function _ruta1(address c0, address c1, bool zf) internal pure returns (GiwaV4Router.Hop[] memory p) {
        p = new GiwaV4Router.Hop[](1); p[0] = _hop(c0, c1, zf);
    }

    function test_swap_normal_token_a_token() public {
        vm.prank(user);
        (uint256 spent, uint256 out) = r.swap(address(pm), _ruta1(address(a), address(b), true), 10e18, 20e18, user, block.timestamp);
        assertEq(spent, 10e18); assertEq(out, 20e18);
        assertEq(a.balanceOf(user), 990e18); assertEq(b.balanceOf(user), 1020e18);
        assertEq(a.allowance(user, address(r)), type(uint256).max);
    }

    function test_swap_normal_dos_saltos_y_dos_seguidos() public {
        GiwaV4Router.Hop[] memory p = new GiwaV4Router.Hop[](2);
        p[0] = _hop(address(a), address(b), true);      // a -> b (x2)
        p[1] = _hop(address(b), address(c), true);      // b -> c (x2)
        vm.startPrank(user);
        (, uint256 out) = r.swap(address(pm), p, 1e18, 4e18, user, block.timestamp);
        assertEq(out, 4e18);
        // segundo swap en la MISMA transacción (transient limpio): b -> a
        (, uint256 out2) = r.swap(address(pm), _ruta1(address(a), address(b), false), 4e18, 2e18, user, block.timestamp);
        vm.stopPrank();
        assertEq(out2, 2e18);
        assertEq(c.balanceOf(user), 4e18);
    }

    function test_swap_normal_eth_entrada() public {
        uint256 antes = user.balance;
        vm.prank(user);
        (uint256 spent, uint256 out) = r.swap{value: 1 ether}(address(pm), _ruta1(address(0), address(a), true), 1 ether, 2 ether, user, block.timestamp);
        assertEq(spent, 1 ether); assertEq(out, 2 ether);
        assertEq(user.balance, antes - 1 ether); assertEq(address(r).balance, 0);
    }

    function test_swap_normal_eth_salida() public {
        uint256 antes = user.balance;
        vm.prank(user);
        (, uint256 out) = r.swap(address(pm), _ruta1(address(0), address(a), false), 2e18, 1 ether, user, block.timestamp);
        assertEq(out, 1 ether); assertEq(user.balance, antes + 1 ether);
    }

    function test_pm_malo_honesto_pasa() public {
        malo.config(0, "");
        vm.prank(user);
        (, uint256 out) = r.swap(address(malo), _ruta1(address(a), address(b), true), 10e18, 20e18, user, block.timestamp);
        assertEq(out, 20e18);
    }

    function test_quote_normal() public {
        GiwaV4Router.Hop[] memory p = new GiwaV4Router.Hop[](2);
        p[0] = _hop(address(a), address(b), true);
        p[1] = _hop(address(b), address(c), true);
        (uint256 spent, uint256 out) = r.quote(address(pm), p, 3e18);
        assertEq(spent, 3e18); assertEq(out, 12e18);
        // tras la cotización el transient quedó limpio: un swap normal sigue pasando
        vm.prank(user);
        r.swap(address(pm), _ruta1(address(a), address(b), true), 1e18, 2e18, user, block.timestamp);
    }

    /// El usuario vende 1 A; el PoolManager devuelve una ruta con 500 A y destino el atacante (o el otro token aprobado).
    function test_callback_rechaza_datos_forjados_monto_y_destino() public {
        GiwaV4Router.Hop[] memory p = _ruta1(address(a), address(b), true);
        malo.config(1, abi.encode(false, p, uint256(500e18), atacante));
        vm.prank(user);
        vm.expectRevert(bytes("bad data"));
        r.swap(address(malo), p, 1e18, 0, user, block.timestamp);
        assertEq(a.balanceOf(user), 1000e18);
    }

    function test_callback_rechaza_datos_forjados_otro_token() public {
        GiwaV4Router.Hop[] memory p = _ruta1(address(a), address(c), true);       // vende A
        malo.config(1, abi.encode(false, _ruta1(address(b), address(c), true), uint256(1e18), user));   // cobra B
        vm.prank(user);
        vm.expectRevert(bytes("bad data"));
        r.swap(address(malo), p, 1e18, 0, user, block.timestamp);
        assertEq(b.balanceOf(user), 1000e18);
    }

    function test_callback_rechaza_un_solo_bit_distinto() public {
        GiwaV4Router.Hop[] memory p = _ruta1(address(a), address(b), true);
        bytes memory d = abi.encode(false, p, uint256(1e18), user);
        d[d.length - 1] = bytes1(uint8(d[d.length - 1]) ^ 1);    // `to` con un bit cambiado
        malo.config(1, d);
        vm.prank(user);
        vm.expectRevert(bytes("bad data"));
        r.swap(address(malo), p, 1e18, 0, user, block.timestamp);
    }

    function test_quote_rechaza_datos_forjados_cotizar_false() public {
        GiwaV4Router.Hop[] memory p = _ruta1(address(a), address(b), true);
        // la cotización convertida en swap real (cotizar=false) cobrándole al router/llamador
        malo.config(1, abi.encode(false, p, uint256(1e18), atacante));
        vm.prank(user);
        vm.expectRevert(bytes("bad data"));
        r.quote(address(malo), p, 1e18);
    }

    function test_callback_dos_veces_revierte() public {
        malo.config(2, "");
        vm.prank(user);
        vm.expectRevert(bytes("bad data"));
        r.swap(address(malo), _ruta1(address(a), address(b), true), 1e18, 0, user, block.timestamp);
        assertEq(a.balanceOf(user), 1000e18);
    }

    function test_pm_sin_callback_revierte() public {
        malo.config(3, "");
        vm.prank(user);
        vm.expectRevert(bytes("no callback"));
        r.swap(address(malo), _ruta1(address(a), address(b), true), 1e18, 0, user, block.timestamp);
    }

    /// `spent` sale de lo que el callback saldó, no de lo que devuelve unlock(): un PoolManager que miente
    /// (dice que se gastó 1 wei de 2 ETH) no consigue que el router "reembolse" ETH que ya no tiene
    function test_spent_medido_en_el_callback_no_en_el_retorno() public {
        malo.config(4, "");
        uint256 antes = user.balance;
        vm.prank(user);
        (uint256 spent, uint256 out) = r.swap{value: 2e18}(address(malo), _ruta1(address(0), address(a), true), 2e18, 4e18, user, block.timestamp);
        assertEq(spent, 2e18, "lo saldado de verdad");
        assertEq(out, 4e18);
        assertEq(user.balance, antes - 2e18);
        assertEq(address(r).balance, 0);
    }

    function test_callback_fuera_de_un_swap() public {
        bytes memory d = abi.encode(false, _ruta1(address(a), address(b), true), uint256(1e18), atacante);
        vm.expectRevert(bytes("not pm"));
        r.unlockCallback(d);
        vm.prank(address(pm));                                   // ni siquiera un PoolManager real, fuera del swap
        vm.expectRevert(bytes("not pm"));
        r.unlockCallback(d);
        // y después de un swap terminado tampoco (transient limpio)
        vm.prank(user);
        r.swap(address(pm), _ruta1(address(a), address(b), true), 1e18, 2e18, user, block.timestamp);
        vm.prank(address(pm));
        vm.expectRevert(bytes("not pm"));
        r.unlockCallback(d);
    }
}
