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

/// Órdenes 24/7 sin fork (EIP-7702 con el cheatcode de Foundry): forge test --match-contract Orders247Test
contract Orders247Test is Test {
    GiwaDelegate del; GiwaExecutor ex; GiwaKeepers ks; GiwaRefVault vault;
    MTok2 meme; CurvaMsgSender curva;
    address tes = address(0x7E50); address keeper = address(0xC0FFEE); address guardian = address(0x6A2D);
    address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant P = 1000e18;                 // 1000 tokens por ETH
    bytes32 constant TH = keccak256("Order(address token,bool buy,uint256 amount,uint16 bps,uint256 minPrice,uint256 maxGas,uint8 kind,uint256 trigger,uint40 deadline,uint256 nonce,address ref1,address ref2)");

    function setUp() public {
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        address[] memory k = new address[](1); k[0] = keeper;
        ks = new GiwaKeepers(address(this), guardian, k, tes);
        del = new GiwaDelegate(address(vault), address(ks));
        ex = del.executor();
        meme = new MTok2(); curva = new CurvaMsgSender(meme, P); vm.deal(address(curva), 100 ether);
        yo = vm.addr(pk); vm.deal(yo, 10 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }

    // ---------------------------------------------------------------- helpers
    function _compra(uint256 amount, uint256 minPrice, uint256 nonce) internal view returns (GiwaDelegate.Order memory o) {
        o = GiwaDelegate.Order({token: address(meme), buy: true, amount: amount, bps: 0, minPrice: minPrice, maxGas: 0.002 ether,
            kind: 0, trigger: 1e15, deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    function _venta(address token, uint16 bps, uint256 amount, uint256 minPrice, uint256 nonce) internal view returns (GiwaDelegate.Order memory o) {
        o = GiwaDelegate.Order({token: token, buy: false, amount: amount, bps: bps, minPrice: minPrice, maxGas: 0.002 ether,
            kind: 2, trigger: 2e15, deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    /// EIP-712 armado a mano (independiente de hashOrder)
    function _digest(address w, GiwaDelegate.Order memory o) internal view returns (bytes32) {
        bytes32 ds = keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("GiwaDelegate"), keccak256("1"), block.chainid, w));
        bytes32 sh = keccak256(abi.encodePacked(abi.encode(TH, o.token, o.buy, o.amount, o.bps, o.minPrice, o.maxGas),
            abi.encode(o.kind, o.trigger, o.deadline, o.nonce, o.ref1, o.ref2)));
        return keccak256(abi.encodePacked("\x19\x01", ds, sh));
    }
    function _firmar(uint256 k, address w, GiwaDelegate.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(k, _digest(w, o));
        return abi.encodePacked(r, s, v);
    }
    function _st(address to, uint256 v, bytes memory d, uint256 patch) internal pure returns (GiwaExecutor.Step memory) { return GiwaExecutor.Step(to, v, d, patch); }
    function _patch(address asset, uint256 off) internal pure returns (uint256) { return (uint256(uint160(asset)) << 32) | (off + 1); }
    function _l1(GiwaExecutor.Step memory a) internal pure returns (GiwaExecutor.Step[] memory l) { l = new GiwaExecutor.Step[](1); l[0] = a; }
    function _l2(GiwaExecutor.Step memory a, GiwaExecutor.Step memory b) internal pure returns (GiwaExecutor.Step[] memory l) { l = new GiwaExecutor.Step[](2); l[0] = a; l[1] = b; }
    function _l3(GiwaExecutor.Step memory a, GiwaExecutor.Step memory b, GiwaExecutor.Step memory c) internal pure returns (GiwaExecutor.Step[] memory l) { l = new GiwaExecutor.Step[](3); l[0] = a; l[1] = b; l[2] = c; }
    function _sinExtra() internal pure returns (address[] memory) { return new address[](0); }
    function _pasosCompra() internal view returns (GiwaExecutor.Step[] memory) { return _l1(_st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0)); }
    function _pasosVenta() internal view returns (GiwaExecutor.Step[] memory) {
        return _l2(_st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(curva), type(uint256).max)), 0),
                   _st(address(curva), 0, abi.encodeCall(CurvaMsgSender.sell, (0)), _patch(address(meme), 4)));
    }
    function _ejec(GiwaDelegate.Order memory o, bytes memory sig, GiwaExecutor.Step[] memory st, uint256 gasPay) internal {
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sig, st, gasPay, _sinExtra(), false);
    }
    function _yo() internal view returns (GiwaDelegate) { return GiwaDelegate(payable(yo)); }

    // ---------------------------------------------------------------- básicos
    function test_delegado_y_codehash() public view {
        assertEq(yo.code, abi.encodePacked(hex"ef0100", address(del)));
        assertEq(yo.codehash, ex.walletCodeHash());
        assertEq(ex.delegate(), address(del));
        assertEq(del.VERSION(), "3.3.0"); assertEq(ex.VERSION(), "1.1.0"); assertEq(ks.VERSION(), "2.1.0");
    }

    function test_hash_eip712_igual_al_manual() public view {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 7);
        o.ref1 = ref1; o.ref2 = ref2;
        assertEq(_yo().hashOrder(o), _digest(yo, o));
        assertEq(del.ORDER_TYPEHASH(), TH);
        (bytes1 f, string memory n, string memory v, uint256 c, address vc, bytes32 salt, uint256[] memory e) = _yo().eip712Domain();
        assertEq(f, hex"0f"); assertEq(n, "GiwaDelegate"); assertEq(v, "1"); assertEq(c, block.chainid); assertEq(vc, yo); assertEq(salt, bytes32(0)); assertEq(e.length, 0);
    }

    /// compra en una curva que manda los tokens a msg.sender (el ejecutor los reenvía); cuentas exactas
    function test_compra_curva_msg_sender() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 1);
        bytes memory sig = _firmar(pk, yo, o);
        uint256 fee = uint256(1 ether) * 100 / 9900;
        vm.expectEmit(true, true, false, true, yo);
        emit GiwaDelegate.OrderExecuted(1, address(meme), true, 1 ether, 1000e18, fee, 0.001 ether, 0, 1e15, false);
        _ejec(o, sig, _pasosCompra(), 0.001 ether);
        assertEq(meme.balanceOf(yo), 1000e18);
        assertEq(yo.balance, 10 ether - 1 ether - fee - 0.001 ether);
        assertEq(tes.balance, fee);
        assertEq(keeper.balance, 0.001 ether);
        assertEq(address(ex).balance, 0); assertEq(meme.balanceOf(address(ex)), 0);
        assertTrue(_yo().orderUsed(1));
    }

    /// venta de TODO (bps 10000) en una curva que paga con transfer (2300 de gas) al ejecutor
    function test_venta_todo_curva_paga_con_transfer() public {
        meme.mint(yo, 2000e18);
        GiwaDelegate.Order memory o = _venta(address(meme), 10000, 0, 0.00098e18, 2);   // ≥ 0,00098 ETH por token neto
        uint256 recibido = 2 ether; uint256 fee = recibido / 100;
        _ejec(o, _firmar(pk, yo, o), _pasosVenta(), 0.001 ether);
        assertEq(meme.balanceOf(yo), 0);
        assertEq(yo.balance, 10 ether + recibido - fee - 0.001 ether);
        assertEq(tes.balance, fee);
        assertEq(keeper.balance, 0.001 ether);
        assertEq(meme.allowance(address(ex), address(curva)), 0, "approve residual");
        assertEq(address(ex).balance, 0); assertEq(meme.balanceOf(address(ex)), 0);
    }

    function test_venta_parcial_bps_y_amount() public {
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = _venta(address(meme), 5000, 0, 0.00098e18, 3);
        _ejec(o, _firmar(pk, yo, o), _pasosVenta(), 0);
        assertEq(meme.balanceOf(yo), 500e18);
        o = _venta(address(meme), 0, 100e18, 0.00098e18, 4);
        _ejec(o, _firmar(pk, yo, o), _pasosVenta(), 0);
        assertEq(meme.balanceOf(yo), 400e18);
        assertEq(yo.balance, 10 ether + 0.6 ether - 0.006 ether);
    }

    // ---------------------------------------------------------------- pool V2 (con patch de montos)
    function _par() internal returns (MWeth2 weth, PairV2Mock par) {
        weth = new MWeth2(); par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
    }
    function _out(uint256 aIn, uint256 rIn, uint256 rOut) internal pure returns (uint256) { return (aIn * 9970 * rOut) / (rIn * 10000 + aIn * 9970); }

    function test_compra_y_venta_par_v2() public {
        (MWeth2 weth, PairV2Mock par) = _par();
        uint256 out = _out(1 ether, 100 ether, 100_000e18);
        GiwaExecutor.Step[] memory st = _l3(
            _st(address(weth), type(uint256).max, abi.encodeCall(MWeth2.deposit, ()), 0),                       // todo el ETH → WETH
            _st(address(weth), 0, abi.encodeCall(MTok2.transfer, (address(par), 0)), _patch(address(weth), 36)), // todo el WETH al par
            _st(address(par), 0, abi.encodeCall(PairV2Mock.swap, (0, out, address(ex), "")), 0));                        // tokens al ejecutor (auditoría A-1: sólo cuenta lo que devuelve el ejecutor)
        GiwaDelegate.Order memory o = _compra(1 ether, 980e18, 10);
        _ejec(o, _firmar(pk, yo, o), st, 0);
        assertEq(meme.balanceOf(yo), out);

        uint256 ethOut = _out(out, 100_000e18 - out, 101 ether);
        st = _l3(
            _st(address(meme), 0, abi.encodeCall(MTok2.transfer, (address(par), 0)), _patch(address(meme), 36)),
            _st(address(par), 0, abi.encodeCall(PairV2Mock.swap, (ethOut, 0, address(ex), "")), 0),
            _st(address(weth), 0, abi.encodeCall(MWeth2.withdraw, (0)), _patch(address(weth), 4)));             // WETH → ETH (transfer 2300)
        o = _venta(address(meme), 10000, 0, 0.00095e18, 11);
        uint256 antes = yo.balance;
        _ejec(o, _firmar(pk, yo, o), st, 0);
        assertEq(yo.balance - antes, ethOut - ethOut / 100);
        assertEq(meme.balanceOf(yo), 0);
    }

    /// dos patas: ETH → quote (curva) → token (curva que cobra en quote); el quote que sobra vuelve por `extra`
    function test_dos_patas_y_extra() public {
        MTok2 q = new MTok2(); CurvaMsgSender cq = new CurvaMsgSender(q, 10e18);      // 10 quote por ETH
        CurvaQuote ct = new CurvaQuote(q, meme, 50e18);                              // 50 tokens por quote
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](3);
        st[0] = _st(address(cq), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        st[1] = _st(address(q), 0, abi.encodeCall(MTok2.approve, (address(ct), type(uint256).max)), 0);
        st[2] = _st(address(ct), 0, abi.encodeCall(CurvaQuote.buy, (9e18)), 0);       // usa 9 de los 10 quote: 1 sobra
        address[] memory extra = new address[](1); extra[0] = address(q);
        GiwaDelegate.Order memory o = _compra(1 ether, 400e18, 12);
        vm.prank(keeper); _yo().executeOrder(o, _firmar(pk, yo, o), st, 0, extra, false);
        assertEq(meme.balanceOf(yo), 450e18);
        assertEq(q.balanceOf(yo), 1e18, "sobrante a la wallet");
        assertEq(q.balanceOf(address(ex)), 0);
        assertEq(q.allowance(address(ex), address(ct)), 0);
    }

    // ---------------------------------------------------------------- tokens con tax y raros
    function test_token_con_tax_compra_y_venta() public {
        TaxTok2 t = new TaxTok2(500); CurvaTax c = new CurvaTax(t, P); vm.deal(address(c), 10 ether);
        // compra: curva → ejecutor (−5 %) → wallet (−5 %) = 902,5 por ETH
        GiwaDelegate.Order memory o = _compra(1 ether, 950e18, 20); o.token = address(t);
        GiwaExecutor.Step[] memory st = _l1(_st(address(c), type(uint256).max, abi.encodeCall(CurvaTax.buy, ()), 0));
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));     // el mínimo se mide en la wallet, tax incluido
        _yo().executeOrder(o, sig, st, 0, _sinExtra(), false);
        o.minPrice = 900e18; o.nonce = 21;
        _ejec(o, _firmar(pk, yo, o), st, 0);
        assertEq(t.balanceOf(yo), 902.5e18);
        // venta de todo: wallet → ejecutor (−5 %), ejecutor → curva (−5 %, monto con patch = saldo real del ejecutor)
        st = _l2(_st(address(t), 0, abi.encodeCall(TaxTok2.approve, (address(c), type(uint256).max)), 0),
                 _st(address(c), 0, abi.encodeCall(CurvaTax.sell, (0)), _patch(address(t), 4)));
        o = _venta(address(t), 10000, 0, 0.00089e18, 22);
        uint256 antes = yo.balance;
        _ejec(o, _firmar(pk, yo, o), st, 0);
        uint256 eth = (902.5e18 * 9025 / 10000) * 1e18 / P;
        assertEq(yo.balance - antes, eth - eth / 100);
        assertEq(t.balanceOf(yo), 0); assertEq(t.balanceOf(address(ex)), 0);
    }

    /// token sin valores de retorno y que rechaza approve(x, 0): la orden igual se ejecuta (el reseteo no revierte)
    function test_token_raro_sin_retorno() public {
        TokRaro t = new TokRaro(); CurvaRara c = new CurvaRara(t, P); vm.deal(address(c), 10 ether);
        GiwaDelegate.Order memory o = _compra(0.5 ether, 990e18, 30); o.token = address(t);
        _ejec(o, _firmar(pk, yo, o), _l1(_st(address(c), type(uint256).max, abi.encodeCall(CurvaRara.buy, ()), 0)), 0);
        assertEq(t.balanceOf(yo), 500e18);
        o = _venta(address(t), 10000, 0, 0.00098e18, 31);
        GiwaExecutor.Step[] memory st = _l2(_st(address(t), 0, abi.encodeCall(TokRaro.approve, (address(c), 500e18)), 0),
                                            _st(address(c), 0, abi.encodeCall(CurvaRara.sell, (500e18)), 0));
        _ejec(o, _firmar(pk, yo, o), st, 0);
        assertEq(t.balanceOf(yo), 0);
    }

    /// curva que devuelve parte del ETH: el mínimo es sobre amountIn entero (no hay llenados parciales a peor precio)
    function test_curva_que_devuelve_eth() public {
        curva.setDevolver(30);
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 40);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        // con precio suficiente aunque devuelva: fee sobre lo que de verdad salió (0,7 ETH)
        curva.setPrecio(2000e18);
        _ejec(o, sig, _pasosCompra(), 0);
        uint256 fee = uint256(0.7 ether) * 100 / 9900;
        assertEq(yo.balance, 10 ether - 0.7 ether - fee);
        assertEq(tes.balance, fee);
        assertEq(meme.balanceOf(yo), 1400e18);
    }

    // ---------------------------------------------------------------- keeper malicioso
    function test_solo_keeper_registrado() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 50);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("not keeper"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        vm.prank(guardian); ks.revokeKeeper(keeper);                                  // el guardián saca al keeper al instante
        vm.prank(keeper); vm.expectRevert(bytes("not keeper"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        vm.prank(guardian); vm.expectRevert(bytes("not owner"));                      // pero no puede sumar
        ks.setKeeper(guardian, true);
        ks.setKeeper(keeper, true);
        _ejec(o, sig, _pasosCompra(), 0);
    }

    function test_keeper_se_queda_el_eth_revierte() public {
        PadMalo m = new PadMalo();
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 51);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        _yo().executeOrder(o, sig, _l1(_st(address(m), type(uint256).max, abi.encodeCall(PadMalo.comer, ()), 0)), 0, _sinExtra(), false);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        _yo().executeOrder(o, sig, _l1(_st(keeper, type(uint256).max, "", 0)), 0, _sinExtra(), false);
        assertEq(yo.balance, 10 ether); assertFalse(_yo().orderUsed(51));
    }

    function test_keeper_se_lleva_los_tokens_revierte() public {
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = _venta(address(meme), 10000, 0, 0.00098e18, 52);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("nothing received"));
        _yo().executeOrder(o, sig, _l1(_st(address(meme), 0, abi.encodeCall(MTok2.transfer, (keeper, 1000e18)), 0)), 0, _sinExtra(), false);
        // vende a precio peor que el firmado (y se queda la diferencia): revierte
        curva.setPrecio(1100e18);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));
        _yo().executeOrder(o, sig, _pasosVenta(), 0, _sinExtra(), false);
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    function test_keeper_gas_tope() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 53);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("gas"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0.002 ether + 1, _sinExtra(), false);
        _ejec(o, sig, _pasosCompra(), 0.002 ether);
        assertEq(keeper.balance, 0.002 ether);
    }

    /// venta: el gas sale de lo recibido y el neto igual tiene que cubrir el mínimo
    function test_venta_gas_no_baja_del_minimo() public {
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = _venta(address(meme), 10000, 0, 0.00099e18, 54);   // neto ≥ 0,99 ETH: el fee ya lo deja justo
        o.maxGas = 0.01 ether;
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));
        _yo().executeOrder(o, sig, _pasosVenta(), 1, _sinExtra(), false);
        _ejec(o, sig, _pasosVenta(), 0);
        assertEq(yo.balance, 10 ether + 0.99 ether);
    }

    function test_keeper_cambia_campos_firma_invalida() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 55);
        bytes memory sig = _firmar(pk, yo, o);
        GiwaDelegate.Order memory m = _compra(1 ether, 990e18, 55); m.ref1 = keeper;    // se pone de referido
        vm.prank(keeper); vm.expectRevert(bytes("bad sig")); _yo().executeOrder(m, sig, _pasosCompra(), 0, _sinExtra(), false);
        m = _compra(1 ether, 1, 55);                                                    // baja el mínimo
        vm.prank(keeper); vm.expectRevert(bytes("bad sig")); _yo().executeOrder(m, sig, _pasosCompra(), 0, _sinExtra(), false);
        m = _compra(5 ether, 990e18, 55);                                               // sube el monto
        vm.prank(keeper); vm.expectRevert(bytes("bad sig")); _yo().executeOrder(m, sig, _pasosCompra(), 0, _sinExtra(), false);
        m = _compra(1 ether, 990e18, 55); m.maxGas = 1 ether;                           // sube su gas
        vm.prank(keeper); vm.expectRevert(bytes("bad sig")); _yo().executeOrder(m, sig, _pasosCompra(), 0.5 ether, _sinExtra(), false);
        m = _compra(1 ether, 990e18, 55); m.deadline += 1;
        vm.prank(keeper); vm.expectRevert(bytes("bad sig")); _yo().executeOrder(m, sig, _pasosCompra(), 0, _sinExtra(), false);
    }

    /// los pasos no pueden llamar a la wallet ni al ejecutor, y lo que llamen no puede usar execute/cancel de la wallet
    function test_pasos_no_tocan_la_wallet() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 56);
        bytes memory sig = _firmar(pk, yo, o);
        GiwaDelegate.Call[] memory c = new GiwaDelegate.Call[](1); c[0] = GiwaDelegate.Call(keeper, 5 ether, "");
        bytes memory exec = abi.encodeCall(GiwaDelegate.execute, (c, address(0), true, 0, address(0), address(0)));
        vm.prank(keeper); vm.expectRevert(bytes("bad step"));
        _yo().executeOrder(o, sig, _l1(_st(yo, 0, exec, 0)), 0, _sinExtra(), false);
        vm.prank(keeper); vm.expectRevert(bytes("bad step"));
        _yo().executeOrder(o, sig, _l1(_st(address(ex), 0, "", 0)), 0, _sinExtra(), false);
        PadMalo m = new PadMalo(); m.setReentrada(yo, exec);
        vm.prank(keeper); vm.expectRevert(bytes("only self"));
        _yo().executeOrder(o, sig, _l1(_st(address(m), 0, abi.encodeCall(PadMalo.reentrar, ()), 0)), 0, _sinExtra(), false);
        m.setReentrada(yo, abi.encodeCall(GiwaDelegate.cancelOrder, (99)));
        vm.prank(keeper); vm.expectRevert(bytes("only self"));
        _yo().executeOrder(o, sig, _l1(_st(address(m), 0, abi.encodeCall(PadMalo.reentrar, ()), 0)), 0, _sinExtra(), false);
        assertEq(yo.balance, 10 ether);
    }

    function test_patch_fuera_de_rango() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 57);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("bad patch"));
        _yo().executeOrder(o, sig, _l1(_st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), _patch(address(0), 0))), 0, _sinExtra(), false);
        vm.prank(keeper); vm.expectRevert(bytes("bad patch"));
        _yo().executeOrder(o, sig, _l1(_st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.sell, (0)), _patch(address(0), 6))), 0, _sinExtra(), false);
    }

    // ---------------------------------------------------------------- reentrada
    /// un launchpad (aunque sea keeper) que reentra a executeOrder durante la ejecución: candado transitorio
    function test_reentrada_launchpad_a_executeOrder() public {
        PadMalo m = new PadMalo(); ks.setKeeper(address(m), true);
        GiwaDelegate.Order memory b = _compra(1 ether, 990e18, 61);
        m.setReentrada(yo, abi.encodeCall(GiwaDelegate.executeOrder, (b, _firmar(pk, yo, b), _pasosCompra(), 0, _sinExtra(), false)));
        GiwaDelegate.Order memory a = _compra(1 ether, 990e18, 60);
        bytes memory sig = _firmar(pk, yo, a);
        GiwaExecutor.Step[] memory st = _l2(_st(address(m), 0, abi.encodeCall(PadMalo.reentrar, ()), 0), _pasosCompra()[0]);
        vm.prank(keeper); vm.expectRevert(bytes("reentrant"));
        _yo().executeOrder(a, sig, st, 0, _sinExtra(), false);
    }

    /// un keeper-contrato que reentra al cobrar el gas: revierte todo
    function test_reentrada_keeper_al_cobrar_gas() public {
        KeeperContrato kc = new KeeperContrato(); ks.setKeeper(address(kc), true);
        GiwaDelegate.Order memory b = _compra(1 ether, 990e18, 63);
        kc.setReentrada(yo, abi.encodeCall(GiwaDelegate.executeOrder, (b, _firmar(pk, yo, b), _pasosCompra(), 0, _sinExtra(), false)));
        GiwaDelegate.Order memory a = _compra(1 ether, 990e18, 62);
        bytes memory d = abi.encodeCall(GiwaDelegate.executeOrder, (a, _firmar(pk, yo, a), _pasosCompra(), 0.001 ether, _sinExtra(), false));
        vm.expectRevert(bytes("gas pay"));
        kc.llamar(yo, d);
        assertFalse(_yo().orderUsed(62)); assertFalse(_yo().orderUsed(63));
    }

    /// durante la orden de A, un keeper-contrato llamado desde los pasos dispara la orden de OTRA wallet B: B no puede usar el
    /// ejecutor mientras tiene los fondos de A (candado del ejecutor), así que no se puede llevar lo de A al barrer
    function test_reentrada_otra_wallet_al_ejecutor() public {
        KeeperContrato kc = new KeeperContrato(); ks.setKeeper(address(kc), true);
        uint256 pk2 = 0xB0B; address w2 = vm.addr(pk2); vm.deal(w2, 10 ether);
        vm.signAndAttachDelegation(address(del), pk2);
        GiwaDelegate.Order memory b = _compra(0.1 ether, 990e18, 1); b.token = address(meme);
        bytes memory db = abi.encodeCall(GiwaDelegate.executeOrder, (b, _firmar(pk2, w2, b), _pasosCompra(), 0, _sinExtra(), false));
        GiwaDelegate.Order memory a = _compra(1 ether, 990e18, 67);
        bytes memory sig = _firmar(pk, yo, a);
        GiwaExecutor.Step[] memory st = _l2(_st(address(kc), 0, abi.encodeCall(KeeperContrato.llamar, (w2, db)), 0), _pasosCompra()[0]);
        vm.prank(keeper); vm.expectRevert(bytes("reentrant"));
        _yo().executeOrder(a, sig, st, 0, _sinExtra(), false);
    }

    /// el candado se libera: dos órdenes de la misma wallet en una sola tx del keeper
    function test_dos_ordenes_en_una_tx() public {
        KeeperContrato kc = new KeeperContrato(); ks.setKeeper(address(kc), true);
        GiwaDelegate.Order memory a = _compra(1 ether, 990e18, 64);
        GiwaDelegate.Order memory b = _compra(1 ether, 990e18, 65);
        kc.dos(yo, abi.encodeCall(GiwaDelegate.executeOrder, (a, _firmar(pk, yo, a), _pasosCompra(), 0.001 ether, _sinExtra(), false)),
                   abi.encodeCall(GiwaDelegate.executeOrder, (b, _firmar(pk, yo, b), _pasosCompra(), 0.001 ether, _sinExtra(), false)));
        assertEq(meme.balanceOf(yo), 2000e18);
        assertEq(address(kc).balance, 0.002 ether);
    }

    /// la ventana entre transfer y run: un hook del token que llama run para llevarse los tokens no puede
    function test_hook_del_token_no_puede_usar_el_ejecutor() public {
        TokHook2 t = new TokHook2(); CurvaGen c = new CurvaGen(address(t), P); vm.deal(address(c), 10 ether);
        t.mint(yo, 1000e18);
        t.setHook(address(ex), abi.encodeCall(GiwaExecutor.run, (new GiwaExecutor.Step[](0), address(t), _sinExtra())));
        GiwaDelegate.Order memory o = _venta(address(t), 10000, 0, 0.00098e18, 66);
        GiwaExecutor.Step[] memory st = _l2(_st(address(t), 0, abi.encodeCall(TokHook2.approve, (address(c), type(uint256).max)), 0),
                                            _st(address(c), 0, abi.encodeCall(CurvaGen.sell, (0)), _patch(address(t), 4)));
        _ejec(o, _firmar(pk, yo, o), st, 0);
        assertTrue(t.hookCorrio()); assertFalse(t.hookOk(), "el hook pudo usar el ejecutor");
        assertEq(t.balanceOf(address(t)), 0);
        assertEq(yo.balance, 10 ether + 0.99 ether);
    }

    /// nadie más que una wallet delegada a ESTE GiwaDelegate puede usar el ejecutor
    function test_run_solo_wallets_giwa() public {
        vm.deal(address(this), 1 ether);
        vm.expectRevert(bytes("only giwa wallet"));
        ex.run{value: 1}(new GiwaExecutor.Step[](0), address(meme), _sinExtra());
        DelegateFalso f = new DelegateFalso();
        uint256 pk3 = 0xF00D; address w3 = vm.addr(pk3); vm.deal(w3, 1 ether);
        vm.signAndAttachDelegation(address(f), pk3);
        vm.expectRevert(bytes("only giwa wallet"));
        DelegateFalso(payable(w3)).usar(address(ex), new GiwaExecutor.Step[](0), address(meme));
        // otro GiwaDelegate (otro despliegue) tampoco: cada ejecutor es de su delegate
        GiwaDelegate d2 = new GiwaDelegate(address(vault), address(ks));
        assertTrue(address(d2.executor()) != address(ex));
    }

    // ---------------------------------------------------------------- replay, cancelación, firma, vencimiento
    function test_replay_misma_orden() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 70);
        bytes memory sig = _firmar(pk, yo, o);
        _ejec(o, sig, _pasosCompra(), 0);
        vm.prank(keeper); vm.expectRevert(bytes("used"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
    }

    function test_replay_otra_wallet_y_otra_red() public {
        uint256 pk2 = 0xB0B; address w2 = vm.addr(pk2); vm.deal(w2, 10 ether);
        vm.signAndAttachDelegation(address(del), pk2);
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 71);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));                          // firma de yo en la wallet w2
        GiwaDelegate(payable(w2)).executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        bytes memory sigW2Dominio = _firmar(pk, w2, o);                                // aunque firme con el dominio de w2
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));
        GiwaDelegate(payable(w2)).executeOrder(o, sigW2Dominio, _pasosCompra(), 0, _sinExtra(), false);
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));                          // en el contrato del delegate (sin delegar)
        del.executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        vm.chainId(9134);
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));                          // otra red
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
    }

    function test_cancelacion() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 72);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("only self")); _yo().cancelOrder(72);
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("only self")); _yo().cancelOrders(0, type(uint256).max);
        vm.expectEmit(true, false, false, false, yo); emit GiwaDelegate.OrderCancelled(72);
        vm.prank(yo); _yo().cancelOrder(72);                                            // tx de la wallet a sí misma
        assertTrue(_yo().orderUsed(72));
        vm.prank(keeper); vm.expectRevert(bytes("used"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        // varias de una vez (palabra 1 = nonces 256..511) y desde execute
        GiwaDelegate.Call[] memory c = new GiwaDelegate.Call[](1);
        c[0] = GiwaDelegate.Call(yo, 0, abi.encodeCall(GiwaDelegate.cancelOrders, (1, (1 << 3) | (1 << 7))));
        vm.prank(yo); vm.expectRevert(bytes("nothing spent"));                          // execute exige que se mueva algo (igual que siempre)
        _yo().execute(c, address(0), true, 0, address(0), address(0));
        vm.prank(yo); _yo().cancelOrders(1, (1 << 3) | (1 << 7));
        assertTrue(_yo().orderUsed(259)); assertTrue(_yo().orderUsed(263)); assertFalse(_yo().orderUsed(260));
        assertEq(_yo().nonceBitmap(1), (1 << 3) | (1 << 7));
    }

    function test_firmas_invalidas() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 73);
        bytes32 h = _digest(yo, o);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, h);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes[] memory malas = new bytes[](6);
        malas[0] = _firmar(0xB0B, yo, o);                                               // otra llave
        malas[1] = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));   // s alto (maleable)
        malas[2] = abi.encodePacked(r, s);                                              // 64 bytes
        malas[3] = abi.encodePacked(r, s, uint8(v - 27));                               // v 0/1
        malas[4] = new bytes(65);                                                       // firmante 0
        malas[5] = abi.encodePacked(r, s, v, uint8(0));                                 // 66 bytes
        for (uint256 i; i < malas.length; i++) {
            vm.prank(keeper); vm.expectRevert(bytes("bad sig"));
            _yo().executeOrder(o, malas[i], _pasosCompra(), 0, _sinExtra(), false);
        }
        _ejec(o, abi.encodePacked(r, s, v), _pasosCompra(), 0);
    }

    function test_vencimiento() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 74);
        bytes memory sig = _firmar(pk, yo, o);
        vm.warp(o.deadline + 1);
        vm.prank(keeper); vm.expectRevert(bytes("expired"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        vm.warp(o.deadline);                                                            // justo en el plazo sí
        _ejec(o, sig, _pasosCompra(), 0);
    }

    /// un intento que revierte no gasta el nonce: la orden sigue viva para el próximo intento
    function test_intento_fallido_no_quema_la_orden() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 75);
        bytes memory sig = _firmar(pk, yo, o);
        curva.setPrecio(900e18);
        vm.prank(keeper); vm.expectRevert(bytes("too little"));
        _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        assertFalse(_yo().orderUsed(75));
        curva.setPrecio(P);
        _ejec(o, sig, _pasosCompra(), 0);
        assertTrue(_yo().orderUsed(75));
    }

    function test_validaciones_de_la_orden() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 0, 76);                         // sin mínimo = cheque en blanco
        vm.prank(keeper); vm.expectRevert(bytes("min out")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false);
        o = _compra(1 ether, 990e18, 77); o.bps = 1;                                    // la compra no usa bps
        vm.prank(keeper); vm.expectRevert(bytes("amount")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false);
        o = _compra(0, 990e18, 78);
        vm.prank(keeper); vm.expectRevert(bytes("amount")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false);
        o = _venta(address(meme), 10001, 0, 1, 80);
        vm.prank(keeper); vm.expectRevert(bytes("bps")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosVenta(), 0, _sinExtra(), false);
        o = _venta(address(meme), 10000, 0, 1, 81);                                     // sin saldo
        vm.prank(keeper); vm.expectRevert(bytes("amount")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosVenta(), 0, _sinExtra(), false);
        o = _compra(20 ether, 990e18, 82);                                              // la wallet no tiene 20 ETH
        vm.prank(keeper); vm.expectRevert(); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false);
        o = _compra(9.95 ether, 990e18, 83);                                            // alcanza para el monto pero no para el fee
        vm.prank(keeper); vm.expectRevert(bytes("fee eth")); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false);
    }

    // ---------------------------------------------------------------- referidos
    function test_referidos_compra_y_venta() public {
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 90); o.ref1 = ref1; o.ref2 = ref2;
        _ejec(o, _firmar(pk, yo, o), _pasosCompra(), 0);
        uint256 fee = uint256(1 ether) * 90 / 9910;
        uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000;                          // la bóveda lo reparte 25:3
        assertEq(vault.balanceOf(ref2), ref * 300 / 2800); assertEq(vault.balanceOf(ref1), ref - ref * 300 / 2800);
        assertEq(tes.balance, fee - ref);
        assertEq(yo.balance, 9 ether - fee);
        o = _venta(address(meme), 10000, 0, 0.00098e18, 91); o.ref1 = ref1;
        uint256 t0 = tes.balance; uint256 v1 = vault.balanceOf(ref1);
        _ejec(o, _firmar(pk, yo, o), _pasosVenta(), 0);
        uint256 f2 = 1 ether * 90 / 10000;
        assertEq(vault.balanceOf(ref1) - v1, f2 * 2500 / 10000);
        assertEq(tes.balance - t0, f2 - f2 * 2500 / 10000);
        assertEq(yo.balance, 9 ether - fee + 1 ether - f2);
    }

    function test_referidos_invalidos() public {
        address[2][4] memory malos = [[address(0), ref2], [yo, address(0)], [ref1, ref1], [tes, address(0)]];
        for (uint256 i; i < 4; i++) {
            GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 92 + i); o.ref1 = malos[i][0]; o.ref2 = malos[i][1];
            bytes memory sig = _firmar(pk, yo, o);
            vm.prank(keeper); vm.expectRevert(bytes("bad referrer"));
            _yo().executeOrder(o, sig, _pasosCompra(), 0, _sinExtra(), false);
        }
        GiwaDelegate.Order memory o2 = _compra(1 ether, 990e18, 96); o2.ref1 = ref1; o2.ref2 = yo;
        bytes memory sig2 = _firmar(pk, yo, o2);
        vm.prank(keeper); vm.expectRevert(bytes("bad referrer"));
        _yo().executeOrder(o2, sig2, _pasosCompra(), 0, _sinExtra(), false);
    }

    function test_ref_skipped_boveda_rechaza() public {
        GiwaDelegate d2 = new GiwaDelegate(address(new VaultRechaza()), address(ks));
        uint256 pk2 = 0xB0B0; address w = vm.addr(pk2); vm.deal(w, 10 ether);
        vm.signAndAttachDelegation(address(d2), pk2);
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 97); o.ref1 = ref1; o.ref2 = ref2;
        uint256 fee = uint256(1 ether) * 90 / 9910;
        vm.expectEmit(true, true, false, true, w);
        emit GiwaDelegate.RefSkipped(ref1, ref2, fee * 2500 / 10000 + fee * 300 / 10000);
        vm.prank(keeper); GiwaDelegate(payable(w)).executeOrder(o, _firmar(pk2, w, o), _pasosCompra(), 0, _sinExtra(), false);
        assertEq(tes.balance, fee);
    }

    /// con cualquier límite de gas: o revierte o acredita al referidor (nunca lo salta)
    function test_gas_justo_no_salta_al_referidor() public {
        GiwaDelegate.Order memory o = _compra(0.1 ether, 990e18, 98); o.ref1 = address(0xF1); o.ref2 = address(0xF2);
        bytes memory d = abi.encodeCall(GiwaDelegate.executeOrder, (o, _firmar(pk, yo, o), _pasosCompra(), 0, _sinExtra(), false));
        uint256 oks;
        for (uint256 g = 150_000; g <= 700_000; g += 5_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(keeper);
            (bool ok, ) = yo.call{gas: g}(d);
            if (ok) { oks++; assertGt(vault.balanceOf(address(0xF1)), 0, "paso sin acreditar"); }
            vm.revertToState(snap);
        }
        assertGt(oks, 0);
    }

    // ---------------------------------------------------------------- feeInRoute (la ruta pasa por GiwaRouter)
    function _router() internal returns (GiwaRouter r, MWeth2 weth, PairV2Mock par) {
        (weth, par) = _par();
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, feeCfg(tes), address(vault));
    }
    function _hop(address par, address a, address b) internal pure returns (GiwaRouter.Hop[] memory h) { h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(par, 2, a, b); }
    /// compra por el router: value = todo el ETH del ejecutor y amountIn (2ª palabra) con patch = ese mismo saldo
    function _pasosRouterCompra(GiwaRouter r, MWeth2 weth, PairV2Mock par, address r1, address r2) internal view returns (GiwaExecutor.Step[] memory) {
        return _l1(_st(address(r), type(uint256).max,
            abi.encodeCall(GiwaRouter.swap, (_hop(address(par), address(weth), address(meme)), 0, 1, address(ex), false, r1, r2, block.timestamp + 60)), _patch(address(0), 36)));
    }
    function _pasosRouterVenta(GiwaRouter r, MWeth2 weth, PairV2Mock par, address r1, address r2) internal view returns (GiwaExecutor.Step[] memory) {
        return _l2(_st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(r), type(uint256).max)), 0),
            _st(address(r), 0, abi.encodeCall(GiwaRouter.swap, (_hop(address(par), address(meme), address(weth)), 0, 1, address(ex), true, r1, r2, block.timestamp + 60)), _patch(address(meme), 36)));
    }

    function test_fee_en_ruta_compra_y_venta_un_solo_fee() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _router();
        GiwaDelegate.Order memory o = _compra(1 ether, 900e18, 500);
        vm.expectEmit(true, true, false, true, yo);
        emit GiwaDelegate.OrderExecuted(500, address(meme), true, 1 ether, _out(0.99 ether, 100 ether, 100_000e18), 0.01 ether, 0.001 ether, 0, 1e15, true);
        vm.prank(keeper); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosRouterCompra(r, weth, par, address(0), address(0)), 0.001 ether, _sinExtra(), true);
        assertEq(yo.balance, 10 ether - 1 ether - 0.001 ether, "un solo fee: el del router");
        assertEq(tes.balance, 0.01 ether);
        uint256 got = meme.balanceOf(yo);
        o = _venta(address(meme), 10000, 0, 0.0009e18, 501);
        uint256 e0 = yo.balance;
        vm.prank(keeper); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosRouterVenta(r, weth, par, address(0), address(0)), 0, _sinExtra(), true);
        uint256 bruto = _out(got, 100_000e18 - got, 100.99 ether);
        assertEq(yo.balance - e0, bruto - bruto / 100);
        assertEq(tes.balance, 0.01 ether + bruto / 100);
        assertEq(meme.balanceOf(yo), 0);
    }

    function test_fee_en_ruta_con_referidos_firmados() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _router();
        GiwaDelegate.Order memory o = _compra(1 ether, 900e18, 502); o.ref1 = ref1; o.ref2 = ref2;
        vm.prank(keeper); _yo().executeOrder(o, _firmar(pk, yo, o), _pasosRouterCompra(r, weth, par, ref1, ref2), 0, _sinExtra(), true);
        uint256 fee = uint256(1 ether) * 90 / 10000;
        uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000;
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), ref);
        assertEq(tes.balance, fee - ref);
    }

    /// un keeper que dice "feeInRoute" pero opera directo contra el par (sin fee): revierte
    function test_fee_en_ruta_keeper_miente() public {
        (MWeth2 weth, PairV2Mock par) = _par();
        uint256 out = _out(1 ether, 100 ether, 100_000e18);
        GiwaExecutor.Step[] memory st = _l3(
            _st(address(weth), type(uint256).max, abi.encodeCall(MWeth2.deposit, ()), 0),
            _st(address(weth), 0, abi.encodeCall(MTok2.transfer, (address(par), 0)), _patch(address(weth), 36)),
            _st(address(par), 0, abi.encodeCall(PairV2Mock.swap, (0, out, address(ex), "")), 0));
        GiwaDelegate.Order memory o = _compra(1 ether, 900e18, 503);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, st, 0, _sinExtra(), true);
        _ejec(o, sig, st, 0);                                                           // sin feeInRoute: la wallet cobra su 1 %
        assertEq(tes.balance, uint256(1 ether) * 100 / 9900);
    }

    /// el keeper se pone de referidor en la llamada al router (o cambia el nivel 2 firmado): revierte
    function test_fee_en_ruta_keeper_cambia_referidos() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _router();
        GiwaDelegate.Order memory o = _compra(1 ether, 900e18, 504);
        bytes memory sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, _pasosRouterCompra(r, weth, par, keeper, address(0)), 0, _sinExtra(), true);
        o = _compra(1 ether, 900e18, 505); o.ref1 = ref1; o.ref2 = ref2;
        sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, _pasosRouterCompra(r, weth, par, ref1, keeper), 0, _sinExtra(), true);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, _pasosRouterCompra(r, weth, par, keeper, address(0)), 0, _sinExtra(), true);
        meme.mint(yo, 1000e18);
        o = _venta(address(meme), 10000, 0, 0.0009e18, 506);
        sig = _firmar(pk, yo, o);
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, _pasosRouterVenta(r, weth, par, keeper, address(0)), 0, _sinExtra(), true);
    }

    // ---------------------------------------------------------------- almacenamiento
    function test_solo_slot_erc7201() public {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("giwa.delegate.orders")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, bytes32(0xc2da5a99253d86444fe092d4e5684c840a34789ae20c8055310e2d8c3b7d1f00));
        GiwaDelegate.Order memory o = _compra(1 ether, 990e18, 300);                    // palabra 1, bit 44
        _ejec(o, _firmar(pk, yo, o), _pasosCompra(), 0);
        vm.prank(yo); _yo().cancelOrder(5);
        for (uint256 i; i < 16; i++) assertEq(vm.load(yo, bytes32(i)), bytes32(0));
        assertEq(uint256(vm.load(yo, keccak256(abi.encode(uint256(1), slot)))), 1 << 44);
        assertEq(uint256(vm.load(yo, keccak256(abi.encode(uint256(0), slot)))), 1 << 5);
        // el delegate y el ejecutor no guardan nada
        for (uint256 i; i < 4; i++) { assertEq(vm.load(address(del), bytes32(i)), bytes32(0)); assertEq(vm.load(address(ex), bytes32(i)), bytes32(0)); }
    }

    // ---------------------------------------------------------------- fuzz de cuentas
    function testFuzz_compra_cuentas_exactas(uint96 amt, uint16 gasPay, bool conRef) public {
        uint256 a = bound(uint256(amt), 1e9, 5 ether);
        GiwaDelegate.Order memory o = _compra(a, 990e18, 1000);
        if (conRef) o.ref1 = ref1;
        o.maxGas = 1e6;
        _ejec(o, _firmar(pk, yo, o), _pasosCompra(), bound(gasPay, 0, 1e6));
        uint16 b = conRef ? 90 : 100;
        uint256 fee = a * b / (10000 - b);
        assertEq(10 ether - yo.balance, a + fee + bound(gasPay, 0, 1e6));
        assertEq(meme.balanceOf(yo), a * P / 1e18);
        assertEq(address(ex).balance, 0);
    }

    function testFuzz_venta_neto_minimo(uint96 tokens, uint16 gasPay) public {
        uint256 t = bound(uint256(tokens), 1e15, 50_000e18);   // la curva tiene 100 ETH
        meme.mint(yo, t);
        GiwaDelegate.Order memory o = _venta(address(meme), 10000, 0, 0.00098e18, 1001);
        o.maxGas = 1e6;
        uint256 g = bound(gasPay, 0, 1e6);
        uint256 rec = t * 1e18 / P;
        uint256 net = rec - rec / 100;
        bytes memory sig = _firmar(pk, yo, o);
        if (net < g || net - g < t * 0.00098e18 / 1e18) {
            vm.prank(keeper); vm.expectRevert(bytes("too little"));
            _yo().executeOrder(o, sig, _pasosVenta(), g, _sinExtra(), false);
        } else {
            _ejec(o, sig, _pasosVenta(), g);
            assertEq(yo.balance, 10 ether + net - g);
        }
    }
}
