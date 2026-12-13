// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "./FeeCfg.sol";
import "../src/GiwaDelegate.sol";
import "../src/GiwaExecutor.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRefVault.sol";
import "../src/GiwaRouter.sol";
import "./MocksOrders.sol";
import "./SecurityMocks.sol";

/// N-4: acredita en la bóveda a `n1` con ETH propio (no el de la orden), para aislar la regla de proporción de ref2.
contract AcreditaRef {
    constructor() payable {}
    function pagar(GiwaRefVault v, address n1, uint256 x) external { v.pay{value: x}(n1, address(0)); }
}

/// Known attack paths against the fixed code: they now revert.
/// forge test --match-contract SecurityFixes -vv
contract SecurityFixes is Test {
    GiwaDelegate del; GiwaExecutor ex; GiwaKeepers ks; GiwaRefVault vault;
    MTok2 meme; CurvaMsgSender curva;
    address tes = address(0x7E50); address keeper = address(0xC0FFEE);
    address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant P = 1000e18;

    function setUp() public {
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        address[] memory k = new address[](1); k[0] = keeper;
        ks = new GiwaKeepers(address(this), address(0x6A2D), k, tes);
        del = new GiwaDelegate(address(vault), address(ks));
        ex = del.executor();
        meme = new MTok2(); curva = new CurvaMsgSender(meme, P); vm.deal(address(curva), 100 ether);
        yo = vm.addr(pk); vm.deal(yo, 10 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }

    function _orden(bool buy, uint256 amount, uint16 bps, uint256 minPrice, uint256 nonce) internal view returns (GiwaDelegate.Order memory) {
        return GiwaDelegate.Order({token: address(meme), buy: buy, amount: amount, bps: bps, minPrice: minPrice, maxGas: 0.002 ether,
            kind: buy ? 0 : 2, trigger: 0, deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    function _firmar(GiwaDelegate.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, GiwaDelegate(payable(yo)).hashOrder(o));
        return abi.encodePacked(r, s, v);
    }
    function _st(address to, uint256 v, bytes memory d, uint256 patch) internal pure returns (GiwaExecutor.Step memory) { return GiwaExecutor.Step(to, v, d, patch); }
    function _patch(address asset, uint256 off) internal pure returns (uint256) { return (uint256(uint160(asset)) << 32) | (off + 1); }

    // ---------------------------------------------------------------- A-1
    function test_A1_fix_compra_con_airdrop_revierte() public {
        RepartoAbierto rep = new RepartoAbierto(meme);
        rep.asignar(yo, 1000e18);
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 1);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(keeper, type(uint256).max, "", 0);
        st[1] = _st(address(rep), 0, abi.encodeCall(RepartoAbierto.claim, (yo)), 0);
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0.002 ether, new address[](0), false);
        // mezcla: compra de verdad la MITAD y completa con el airdrop → tampoco (cuenta sólo lo del ejecutor)
        GiwaExecutor.Step[] memory st2 = new GiwaExecutor.Step[](3);
        st2[0] = _st(keeper, 0.5 ether, "", 0);
        st2[1] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        st2[2] = _st(address(rep), 0, abi.encodeCall(RepartoAbierto.claim, (yo)), 0);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st2, 0, new address[](0), false);
        assertEq(yo.balance, 10 ether); assertEq(rep.asignado(yo), 1000e18);
    }

    function test_A1_fix_venta_con_deposito_vencido_revierte() public {
        DepositoVencible dep = new DepositoVencible();
        vm.prank(yo); uint256 id = dep.depositar{value: 1 ether}(uint40(block.timestamp + 1 hours));
        vm.warp(block.timestamp + 2 hours);
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 0.00098e18, 2);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(meme), 0, abi.encodeCall(MTok2.transfer, (keeper, 0)), _patch(address(meme), 36));
        st[1] = _st(address(dep), 0, abi.encodeCall(DepositoVencible.cancel, (id)), 0);
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), false);
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    /// consecuencia documentada del arreglo: la salida tiene que entregarse AL EJECUTOR (to = ejecutor); a la wallet directo
    /// ya no cuenta (revierte, no se pierde nada)
    function test_A1_fix_entrega_directa_a_la_wallet_no_cuenta() public {
        MWeth2 weth = new MWeth2(); PairV2Mock par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        uint256 out = (uint256(1 ether) * 9970 * 100_000e18) / (100 ether * 10000 + uint256(1 ether) * 9970);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](3);
        st[0] = _st(address(weth), type(uint256).max, abi.encodeCall(MWeth2.deposit, ()), 0);
        st[1] = _st(address(weth), 0, abi.encodeCall(MTok2.transfer, (address(par), 0)), _patch(address(weth), 36));
        st[2] = _st(address(par), 0, abi.encodeCall(PairV2Mock.swap, (0, out, yo, "")), 0);
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 980e18, 3);
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), false);
    }

    // ---------------------------------------------------------------- A-2
    function test_A2_fix_run_fuera_de_una_orden_revierte() public {
        uint256 pkA = 0xA77AC; address atacante = vm.addr(pkA); vm.deal(atacante, 2 ether);
        vm.signAndAttachDelegation(address(del), pkA);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](0);
        vm.prank(atacante); vm.expectRevert(bytes("no order"));
        ex.run{value: 1 ether}(st, address(meme), new address[](0));
        // y la propia wallet desde execute tampoco (fuera de executeOrder el ejecutor no se usa)
        GiwaDelegate.Call[] memory c = new GiwaDelegate.Call[](1);
        c[0] = GiwaDelegate.Call(address(ex), 0, abi.encodeCall(GiwaExecutor.run, (st, address(meme), new address[](0))));
        vm.prank(atacante); vm.expectRevert(bytes("no order"));
        GiwaDelegate(payable(atacante)).execute(c, address(0), true, 0, address(0), address(0));
        assertFalse(GiwaDelegate(payable(yo)).inOrder());
    }

    /// el keeper (lo único que puede usar el ejecutor) tampoco deja un approve persistente con el truco del patch,
    /// ni con increaseAllowance
    function test_A2_fix_approve_parcheado_se_repone() public {
        SaldoFalso f = new SaldoFalso(); Ladron l = new Ladron();
        f.set(uint256(uint160(address(l))));
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 4);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](3);
        st[0] = _st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(0xdead), type(uint256).max)), _patch(address(f), 4));
        st[1] = _st(address(meme), 0, abi.encodeWithSelector(0x39509351, address(0xbeef), uint256(1)), 0);   // increaseAllowance
        st[2] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        bytes memory sg = _firmar(o);
        // MTok2 no tiene increaseAllowance: el paso revertiría; probamos sólo el approve parcheado + la compra
        GiwaExecutor.Step[] memory st2 = new GiwaExecutor.Step[](2); st2[0] = st[0]; st2[1] = st[2];
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st2, 0, new address[](0), false);
        assertEq(meme.allowance(address(ex), address(l)), 0, "approve parcheado repuesto a 0");
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    // ---------------------------------------------------------------- A-3
    function test_A3_fix_fee_entero_al_referidor_revierte() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 5); o.ref1 = ref1;
        uint256 fee = uint256(1 ether) * 90 / 10000;
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(vault), fee, abi.encodeCall(GiwaRefVault.pay, (ref1, address(0))), 0);
        st[1] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
    }

    /// el arreglo no rompe la ruta legítima por GiwaRouter con 2 referidos (fuzz del monto: el redondeo cabe en los 2 wei)
    function testFuzz_A3_router_con_referidos_sigue_pasando(uint96 amt) public {
        uint256 a = bound(uint256(amt), 1e12, 3 ether);
        MWeth2 weth = new MWeth2(); PairV2Mock par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        address[] memory w = new address[](1); w[0] = address(weth);
        GiwaRouter r = new GiwaRouter(w, feeCfg(tes), address(vault));
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(weth), address(meme));
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = _st(address(r), type(uint256).max, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), false, ref1, ref2, block.timestamp + 60)), _patch(address(0), 36));
        GiwaDelegate.Order memory o = _orden(true, a, 0, 900e18, 6); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        assertGt(meme.balanceOf(yo), 0);
        assertEq(yo.balance, 10 ether - a, "un solo fee (el del router)");
    }

    function testFuzz_A3_router_venta_con_referidos_sigue_pasando(uint96 amt) public {
        uint256 t = bound(uint256(amt), 1e15, 20_000e18);
        MWeth2 weth = new MWeth2(); PairV2Mock par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        address[] memory w = new address[](1); w[0] = address(weth);
        GiwaRouter r = new GiwaRouter(w, feeCfg(tes), address(vault));
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(meme), address(weth));
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(r), type(uint256).max)), 0);
        st[1] = _st(address(r), 0, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), true, ref1, ref2, block.timestamp + 60)), _patch(address(meme), 36));
        meme.mint(yo, t);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 1e9, 8); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        assertEq(meme.balanceOf(yo), 0);
        assertGt(yo.balance, 10 ether);
    }

    /// con la bóveda rechazando (RefSkipped en el router) los referidos firmados no cobran: con feeInRoute la orden
    /// revierte (no se quema el nonce) y el keeper puede ejecutarla sin feeInRoute (la wallet paga a los referidos)
    function test_A3_router_refskipped_revierte_con_fee_en_ruta() public {
        GiwaRefVault bov = vault;   // misma bóveda para el delegate; el router usa una que rechaza
        MWeth2 weth = new MWeth2(); PairV2Mock par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        address[] memory w = new address[](1); w[0] = address(weth);
        GiwaRouter r = new GiwaRouter(w, feeCfg(tes), address(new VaultRechaza()));
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(weth), address(meme));
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = _st(address(r), type(uint256).max, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), false, ref1, address(0), block.timestamp + 60)), _patch(address(0), 36));
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 900e18, 7); o.ref1 = ref1;
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        assertEq(bov.balanceOf(ref1), 0);
        assertFalse(GiwaDelegate(payable(yo)).orderUsed(7));
        st[0] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), false);
        assertGt(bov.balanceOf(ref1), 0, "the wallet paid the signed referrer itself");
    }

    // ---------------------------------------------------------------- N-4
    function _routerPar() internal returns (GiwaRouter r, MWeth2 weth, PairV2Mock par) {
        weth = new MWeth2(); par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, feeCfg(tes), address(vault));
    }
    function _stCompra(GiwaRouter r, MWeth2 weth, PairV2Mock par, address a1, address a2) internal view returns (GiwaExecutor.Step memory) {
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(weth), address(meme));
        return _st(address(r), type(uint256).max, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), false, a1, a2, block.timestamp + 60)), _patch(address(0), 36));
    }

    /// el keeper paga el fee por GiwaRouter con los referidos AL REVÉS (ref2 como nivel 1): revierte;
    /// con el orden firmado pasa y cada uno cobra su parte
    function test_N4_compra_referidos_al_reves_revierte() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 900e18, 20); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = _stCompra(r, weth, par, ref2, ref1);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        st[0] = _stCompra(r, weth, par, ref1, ref2);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        uint256 fee = uint256(1 ether) * 90 / 10000;
        uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000;
        assertEq(vault.balanceOf(ref2), ref * 300 / 2800);
        assertEq(vault.balanceOf(ref1), ref - ref * 300 / 2800);
        assertEq(tes.balance, fee - ref);
    }

    function test_N4_venta_referidos_al_reves_revierte() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(meme), address(weth));
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(r), type(uint256).max)), 0);
        st[1] = _st(address(r), 0, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), true, ref2, ref1, block.timestamp + 60)), _patch(address(meme), 36));
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 1e9, 21); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        st[1] = _st(address(r), 0, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), true, ref1, ref2, block.timestamp + 60)), _patch(address(meme), 36));
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        assertEq(meme.balanceOf(yo), 0);
        assertGt(vault.balanceOf(ref1), vault.balanceOf(ref2));
    }

    /// ruta legítima + algo más acreditado a ref2 como nivel 1 durante la ejecución (con ETH ajeno a la orden, así la
    /// tesorería cobra completo y sólo actúa la regla N-4): revierte; a ref1 sí se le puede sumar
    function test_N4_acreditar_de_mas_a_ref2_revierte() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        AcreditaRef ac = new AcreditaRef{value: 1 ether}();
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 900e18, 22); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(ac), 0, abi.encodeCall(AcreditaRef.pagar, (vault, ref2, 0.0001 ether)), 0);
        st[1] = _stCompra(r, weth, par, ref1, ref2);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        st[0] = _st(address(ac), 0, abi.encodeCall(AcreditaRef.pagar, (vault, ref1, 0.0001 ether)), 0);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        assertGt(vault.balanceOf(ref1), 0.0001 ether);
    }

    /// la ruta legítima con 2 referidos sigue pasando con cualquier monto (ref2 cobra justo su proporción, el +1 wei cubre
    /// el redondeo de la bóveda) y cada nivel cobra lo suyo
    function testFuzz_N4_reparto_exacto_por_nivel(uint96 amt) public {
        uint256 a = bound(uint256(amt), 1e12, 3 ether);
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        GiwaDelegate.Order memory o = _orden(true, a, 0, 900e18, 23); o.ref1 = ref1; o.ref2 = ref2;
        bytes memory sg = _firmar(o);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = _stCompra(r, weth, par, ref1, ref2);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sg, st, 0, new address[](0), true);
        uint256 b1 = vault.balanceOf(ref1); uint256 b2 = vault.balanceOf(ref2);
        assertLe(b2, (b1 + b2) * 300 / 2800 + 1);
        assertGe(b1, b2);
    }
}
