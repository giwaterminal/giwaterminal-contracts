// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaDelegate.sol";
import "../src/GiwaExecutor.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRefVault.sol";

/// A token that only moves between its curve and a holder (GIWA.MARKETS / Giwadotfun / Giwagmi before graduation).
contract LockedTok {
    mapping(address => uint256) public balanceOf; mapping(address => mapping(address => uint256)) public allowance;
    address public curve;
    function setCurve(address c) external { curve = c; }
    function mint(address to, uint256 v) external { require(msg.sender == curve, "only curve"); balanceOf[to] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function transfer(address to, uint256 v) external returns (bool) { _mv(msg.sender, to, v); return true; }
    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        uint256 a = allowance[f][msg.sender]; require(a >= v, "allowance"); allowance[f][msg.sender] = a - v; _mv(f, to, v); return true;
    }
    function _mv(address f, address to, uint256 v) private {
        require(f == curve || to == curve, "locked: trade on curve");
        require(balanceOf[f] >= v, "balance"); balanceOf[f] -= v; balanceOf[to] += v;
    }
}

/// Its curve: buy → tokens to `recipient`; sell → pulls from msg.sender, ETH to `recipient`. Price: P tokens per ETH.
contract LockedCurve {
    LockedTok public t; uint256 public P;
    constructor(LockedTok _t, uint256 _p) { t = _t; P = _p; }
    function buy(uint256 minOut, address recipient) external payable {
        uint256 out = (msg.value * P) / 1e18; require(out >= minOut, "min");
        t.mint(address(this), out); t.transfer(recipient, out);
    }
    function sell(uint256 amount, uint256 minOut, address recipient) external {
        uint256 out = (amount * 1e18) / P; require(out >= minOut, "min");
        t.transferFrom(msg.sender, address(this), amount);
        (bool ok, ) = recipient.call{value: out}(""); require(ok, "eth");
    }
    function sweep(address token, address from, address to, uint256 v) external { LockedTok(token).transferFrom(from, to, v); }
    receive() external payable {}
}


/// A locked-token curve that charges the platform fee itself (to test feeInRoute on a direct order): 1 % of the ETH in to
/// the treasury, tokens for the rest.
contract CurveWithFee {
    LockedTok public t; uint256 public P; address public tes;
    constructor(LockedTok _t, uint256 _p, address _tes) { t = _t; P = _p; tes = _tes; }
    function buy(uint256 minOut, address recipient) external payable {
        uint256 fee = msg.value / 100; (bool ok, ) = tes.call{value: fee}(""); require(ok, "fee");
        uint256 out = ((msg.value - fee) * P) / 1e18; require(out >= minOut, "min");
        t.mint(address(this), out); t.transfer(recipient, out);
    }
}

/// ERC-721 / ERC-1155 style operator approval.
contract OperadorMock {
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    function setApprovalForAll(address op, bool on) external { isApprovedForAll[msg.sender][op] = on; }
}

/// executeOrderDirect: the person signs the exact calls; the keeper only chooses when
contract OrdersDirectTest is Test {
    GiwaDelegate del; GiwaKeepers ks; GiwaRefVault vault;
    LockedTok tok; LockedCurve curva; LockedCurve otra;
    address tes = address(0x7E50); address keeper = address(0xC0FFEE); address guardian = address(0x6A2D);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant P = 1000e18;
    bytes32 constant TH = keccak256("Order(address token,bool buy,uint256 amount,uint16 bps,uint256 minPrice,uint256 maxGas,uint8 kind,uint256 trigger,uint40 deadline,uint256 nonce,address ref1,address ref2)");
    bytes32 constant THD = keccak256("DirectOrder(address token,bool buy,uint256 amount,uint16 bps,uint256 minPrice,uint256 maxGas,uint8 kind,uint256 trigger,uint40 deadline,uint256 nonce,address ref1,address ref2,bool feeInRoute,SignedCall[] calls)SignedCall(address to,uint256 value,bytes data,uint32 patch)");
    bytes32 constant THC = keccak256("SignedCall(address to,uint256 value,bytes data,uint32 patch)");

    function setUp() public {
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        address[] memory k = new address[](1); k[0] = keeper;
        ks = new GiwaKeepers(address(this), guardian, k, tes);
        del = new GiwaDelegate(address(vault), address(ks));
        tok = new LockedTok(); curva = new LockedCurve(tok, P); tok.setCurve(address(curva)); vm.deal(address(curva), 100 ether);
        otra = new LockedCurve(tok, P * 2);
        yo = vm.addr(pk); vm.deal(yo, 10 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }

    // ---------------------------------------------------------------- helpers
    function _orden(bool buy, uint256 amount, uint16 bps, uint256 minPrice, uint8 kind, uint256 nonce) internal view returns (GiwaDelegate.Order memory o) {
        o = GiwaDelegate.Order({token: address(tok), buy: buy, amount: amount, bps: bps, minPrice: minPrice, maxGas: 0.002 ether,
            kind: kind, trigger: buy ? 1e15 : 2e15, deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    function _ds(address w) internal view returns (bytes32) {
        return keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"), keccak256("GiwaDelegate"), keccak256("1"), block.chainid, w));
    }
    /// DirectOrder digest built by hand (independent of hashDirectOrder)
    function _digestD(address w, GiwaDelegate.Order memory o, bool inRoute, GiwaDelegate.SignedCall[] memory c) internal view returns (bytes32) {
        bytes memory hs;
        for (uint256 i; i < c.length; i++) hs = abi.encodePacked(hs, keccak256(abi.encode(THC, c[i].to, c[i].value, keccak256(c[i].data), c[i].patch)));
        bytes32 sh = keccak256(abi.encodePacked(abi.encode(THD, o.token, o.buy, o.amount, o.bps, o.minPrice, o.maxGas),
            abi.encode(o.kind, o.trigger, o.deadline, o.nonce, o.ref1, o.ref2, inRoute, keccak256(hs))));
        return keccak256(abi.encodePacked("\x19\x01", _ds(w), sh));
    }
    function _digest(address w, GiwaDelegate.Order memory o) internal view returns (bytes32) {
        bytes32 sh = keccak256(abi.encodePacked(abi.encode(TH, o.token, o.buy, o.amount, o.bps, o.minPrice, o.maxGas),
            abi.encode(o.kind, o.trigger, o.deadline, o.nonce, o.ref1, o.ref2)));
        return keccak256(abi.encodePacked("\x19\x01", _ds(w), sh));
    }
    function _sig(bytes32 h) internal view returns (bytes memory) { (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, h); return abi.encodePacked(r, s, v); }
    function _c(address to, uint256 v, bytes memory d, uint32 patch) internal pure returns (GiwaDelegate.SignedCall memory) { return GiwaDelegate.SignedCall(to, v, d, patch); }
    function _l1(GiwaDelegate.SignedCall memory a) internal pure returns (GiwaDelegate.SignedCall[] memory l) { l = new GiwaDelegate.SignedCall[](1); l[0] = a; }
    function _l2(GiwaDelegate.SignedCall memory a, GiwaDelegate.SignedCall memory b) internal pure returns (GiwaDelegate.SignedCall[] memory l) { l = new GiwaDelegate.SignedCall[](2); l[0] = a; l[1] = b; }
    function _yo() internal view returns (GiwaDelegate) { return GiwaDelegate(payable(yo)); }
    function _comprar(uint256 v) internal view returns (GiwaDelegate.SignedCall[] memory) { return _l1(_c(address(curva), v, abi.encodeCall(LockedCurve.buy, (1, yo)), 0)); }
    /// approve + sell, both with the amount patched (offset 4 + 32 = the 2nd word of approve; offset 4 = the 1st of sell)
    function _vender() internal view returns (GiwaDelegate.SignedCall[] memory) {
        return _l2(_c(address(tok), 0, abi.encodeCall(LockedTok.approve, (address(curva), 0)), 4 + 32 + 1),
                   _c(address(curva), 0, abi.encodeCall(LockedCurve.sell, (0, 1, yo)), 4 + 1));
    }
    function _ejec(GiwaDelegate.Order memory o, GiwaDelegate.SignedCall[] memory c, uint256 gas) internal {
        bytes memory sig = _sig(_digestD(yo, o, false, c));
        vm.prank(keeper); _yo().executeOrderDirect(o, false, c, sig, gas);
    }
    function _falla(GiwaDelegate.Order memory o, GiwaDelegate.SignedCall[] memory c, bytes memory err) internal {
        bytes memory sig = _sig(_digestD(yo, o, false, c));
        vm.prank(keeper); vm.expectRevert(err); _yo().executeOrderDirect(o, false, c, sig, 0);
    }
    function _tener(uint256 tokens) internal {
        vm.deal(address(this), 100 ether); curva.buy{value: (tokens * 1e18) / P}(0, yo);
    }

    // ---------------------------------------------------------------- basics
    function test_typehash_y_hash_manual() public view {
        assertEq(del.DIRECT_ORDER_TYPEHASH(), THD); assertEq(del.SIGNED_CALL_TYPEHASH(), THC);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 0.00098e18, 2, 7);
        assertEq(_yo().hashDirectOrder(o, false, _vender()), _digestD(yo, o, false, _vender()));
        assertEq(_yo().hashDirectOrder(o, true, _vender()), _digestD(yo, o, true, _vender()));
        assertTrue(_yo().hashDirectOrder(o, false, _vender()) != _yo().hashOrder(o));     // a DirectOrder is never a plain Order
        assertEq(_yo().hashOrder(o), _digest(yo, o));                                      // the plain Order hash is unchanged
        assertEq(del.treasury(), tes);
        (address t, uint16 b, uint16 rb) = del.feeConfig(); assertEq(t, tes); assertEq(b, 100); assertEq(rb, 90);
    }

    /// the executor path can't trade a locked token (that's why direct exists)
    function test_el_ejecutor_no_puede_con_token_bloqueado() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 1);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = GiwaExecutor.Step(address(curva), type(uint256).max, abi.encodeCall(LockedCurve.buy, (1, address(del.executor()))), 0);
        vm.prank(keeper); vm.expectRevert();
        _yo().executeOrder(o, _sig(_digest(yo, o)), st, 0, new address[](0), false);
    }

    // ---------------------------------------------------------------- buy
    function test_compra_directa() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 1);
        uint256 fee = uint256(1 ether) * 100 / 9900;
        bytes memory sig = _sig(_digestD(yo, o, false, _comprar(1 ether)));
        vm.expectEmit(true, true, false, true, yo);
        emit GiwaDelegate.OrderExecuted(1, address(tok), true, 1 ether, 1000e18, fee, 0.001 ether, 0, 1e15, false);
        vm.prank(keeper); _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0.001 ether);
        assertEq(tok.balanceOf(yo), 1000e18);
        assertEq(yo.balance, 10 ether - 1 ether - fee - 0.001 ether);
        assertEq(tes.balance, fee); assertEq(keeper.balance, 0.001 ether);
        assertTrue(_yo().orderUsed(1));
    }

    function test_compra_no_puede_gastar_mas_que_amount() public {
        _falla(_orden(true, 1 ether, 0, 990e18, 0, 1), _comprar(2 ether), bytes("value"));     // even if it was signed
    }

    function test_compra_minimo() public {
        _falla(_orden(true, 1 ether, 0, 1001e18, 0, 1), _comprar(1 ether), bytes("too little"));
    }

    function test_compra_con_tokens_a_otro_no_paga() public {
        _falla(_orden(true, 1 ether, 0, 990e18, 0, 1), _l1(_c(address(curva), 1 ether, abi.encodeCall(LockedCurve.buy, (1, address(0xBAD))), 0)), bytes("nothing received"));
    }

    function test_compra_kind_1_trigger() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 1, 2);
        o.trigger = 0.002e18;                                                              // it pays 0.001 per token: far below
        _falla(o, _comprar(1 ether), bytes("trigger"));
        o.trigger = 0.001e18; o.nonce = 3;
        _ejec(o, _comprar(1 ether), 0);
        assertEq(tok.balanceOf(yo), 1000e18);
    }

    // ---------------------------------------------------------------- sell
    function test_venta_directa_todo_con_patch_y_permiso_a_cero() public {
        _tener(2000e18);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 0.00098e18, 2, 2);
        uint256 recibido = 2 ether; uint256 fee = recibido / 100;
        _ejec(o, _vender(), 0.001 ether);
        assertEq(tok.balanceOf(yo), 0);
        assertEq(yo.balance, 10 ether + recibido - fee - 0.001 ether);
        assertEq(tok.allowance(yo, address(curva)), 0);
        assertEq(tes.balance, fee);
    }

    /// an approve with trailing calldata (not exactly 68 bytes) and a setApprovalForAll among the signed calls are
    /// taken back too
    function test_venta_directa_revoca_approve_largo_y_operador() public {
        _tener(2000e18);
        OperadorMock nft = new OperadorMock();
        GiwaDelegate.SignedCall[] memory c = new GiwaDelegate.SignedCall[](3);
        c[0] = _c(address(tok), 0, abi.encodePacked(abi.encodeCall(LockedTok.approve, (address(curva), 0)), bytes32(uint256(1))), 4 + 32 + 1);
        c[1] = _c(address(nft), 0, abi.encodeCall(OperadorMock.setApprovalForAll, (address(curva), true)), 0);
        c[2] = _c(address(curva), 0, abi.encodeCall(LockedCurve.sell, (0, 1, yo)), 4 + 1);
        _ejec(_orden(false, 0, 10000, 0.00098e18, 2, 30), c, 0);
        assertEq(tok.balanceOf(yo), 0);
        assertEq(tok.allowance(yo, address(curva)), 0);
        assertFalse(nft.isApprovedForAll(yo, address(curva)));
    }

    function test_venta_parcial_bps() public {
        _tener(2000e18);
        _ejec(_orden(false, 0, 2500, 0.00098e18, 2, 3), _vender(), 0);
        assertEq(tok.balanceOf(yo), 1500e18);
        assertEq(tok.allowance(yo, address(curva)), 0);
    }

    function test_venta_monto_fijo_sin_patch() public {
        _tener(2000e18);
        GiwaDelegate.SignedCall[] memory c = _l2(_c(address(tok), 0, abi.encodeCall(LockedTok.approve, (address(curva), 500e18)), 0),
                                                 _c(address(curva), 0, abi.encodeCall(LockedCurve.sell, (500e18, 1, yo)), 0));
        _ejec(_orden(false, 500e18, 0, 0.00098e18, 2, 3), c, 0);
        assertEq(tok.balanceOf(yo), 1500e18);
    }

    function test_venta_no_vende_mas_que_amountIn() public {
        _tener(2000e18);
        GiwaDelegate.SignedCall[] memory c = _l2(_c(address(tok), 0, abi.encodeCall(LockedTok.approve, (address(curva), 2000e18)), 0),
                                                 _c(address(curva), 0, abi.encodeCall(LockedCurve.sell, (2000e18, 1, yo)), 0));
        _falla(_orden(false, 0, 2500, 0.00098e18, 2, 3), c, bytes("token lost"));
    }

    function test_venta_con_eth_a_otro_no_paga() public {
        _tener(2000e18);
        GiwaDelegate.SignedCall[] memory c = _l2(_c(address(tok), 0, abi.encodeCall(LockedTok.approve, (address(curva), 0)), 4 + 32 + 1),
                                                 _c(address(curva), 0, abi.encodeCall(LockedCurve.sell, (0, 1, address(0xBAD))), 4 + 1));
        _falla(_orden(false, 0, 10000, 0.00098e18, 2, 4), c, bytes("nothing received"));
    }

    function test_stop_loss_trigger() public {
        _tener(1000e18);
        GiwaDelegate.Order memory o = _orden(false, 0, 10000, 0.00098e18, 3, 5);
        o.trigger = 0.0005e18;                                                             // the stop is far below the price
        _falla(o, _vender(), bytes("trigger"));
    }

    function test_venta_no_lleva_eth() public {
        _tener(1000e18);
        GiwaDelegate.SignedCall[] memory c = _vender(); c[1].value = 1;
        _falla(_orden(false, 0, 10000, 0.00098e18, 2, 6), c, bytes("no value"));
    }

    // ---------------------------------------------------------------- the keeper can only choose WHEN
    function test_el_keeper_no_puede_cambiar_las_llamadas() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 490e18, 0, 6);
        bytes memory sig = _sig(_digestD(yo, o, false, _comprar(1 ether)));
        // another curve, another recipient, another value, a call more: the signature no longer matches
        GiwaDelegate.SignedCall[][4] memory malas;
        malas[0] = _l1(_c(address(otra), 1 ether, abi.encodeCall(LockedCurve.buy, (1, yo)), 0));
        malas[1] = _l1(_c(address(curva), 1 ether, abi.encodeCall(LockedCurve.buy, (1, keeper)), 0));
        malas[2] = _comprar(0.5 ether);
        malas[3] = _l2(_comprar(1 ether)[0], _c(address(curva), 0, abi.encodeCall(LockedCurve.sweep, (address(tok), yo, keeper, 1)), 0));
        for (uint256 i; i < 4; i++) {
            vm.prank(keeper); vm.expectRevert(bytes("bad sig"));
            _yo().executeOrderDirect(o, false, malas[i], sig, 0);
        }
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));
        _yo().executeOrderDirect(o, true, _comprar(1 ether), sig, 0);                     // nor feeInRoute
        vm.prank(keeper); _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0);  // the signed ones go through
        assertEq(tok.balanceOf(yo), 1000e18);
    }

    function test_patch_solo_en_venta_y_dentro_de_data() public {
        _falla(_orden(true, 1 ether, 0, 990e18, 0, 7), _l1(_c(address(curva), 1 ether, abi.encodeCall(LockedCurve.buy, (1, yo)), 4 + 1)), bytes("bad patch"));
        _tener(1000e18);
        GiwaDelegate.SignedCall[] memory c = _vender(); c[1].patch = uint32(c[1].data.length - 31 + 1);
        _falla(_orden(false, 0, 10000, 0.00098e18, 2, 8), c, bytes("bad patch"));
        c = _vender(); c[1].patch = 3 + 1;                                                 // inside the selector
        _falla(_orden(false, 0, 10000, 0.00098e18, 2, 8), c, bytes("bad patch"));
    }

    function test_llamadas_prohibidas_y_cantidad() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 9);
        _falla(o, _l2(_comprar(1 ether)[0], _c(yo, 0, abi.encodeCall(GiwaDelegate.cancelOrder, (77)), 0)), bytes("bad call"));
        _falla(o, _l2(_comprar(1 ether)[0], _c(address(del.executor()), 0, "", 0)), bytes("bad call"));
        _falla(o, new GiwaDelegate.SignedCall[](0), bytes("calls"));
        GiwaDelegate.SignedCall[] memory nueve = new GiwaDelegate.SignedCall[](9);
        for (uint256 i; i < 9; i++) nueve[i] = _c(address(curva), 0.1 ether, abi.encodeCall(LockedCurve.buy, (1, yo)), 0);
        _falla(o, nueve, bytes("calls"));
    }

    function test_varias_llamadas_firmadas() public {
        // the person may sign several calls (e.g. two buys on the same curve): all measured together
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 10);
        _ejec(o, _l2(_c(address(curva), 0.5 ether, abi.encodeCall(LockedCurve.buy, (1, yo)), 0),
                     _c(address(curva), 0.5 ether, abi.encodeCall(LockedCurve.buy, (1, yo)), 0)), 0);
        assertEq(tok.balanceOf(yo), 1000e18);
    }

    function test_solo_keeper_y_nonce_una_vez() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 13);
        bytes memory sig = _sig(_digestD(yo, o, false, _comprar(1 ether)));
        vm.expectRevert(bytes("not keeper"));
        _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0);
        vm.prank(keeper); _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0);
        vm.prank(keeper); vm.expectRevert(bytes("used"));
        _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0);
    }

    function test_gas_y_vencimiento() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 15);
        bytes memory sig = _sig(_digestD(yo, o, false, _comprar(1 ether)));
        vm.prank(keeper); vm.expectRevert(bytes("gas"));
        _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0.003 ether);
        vm.warp(block.timestamp + 2 days);
        vm.prank(keeper); vm.expectRevert(bytes("expired"));
        _yo().executeOrderDirect(o, false, _comprar(1 ether), sig, 0);
    }

    function test_una_firma_de_order_no_sirve_como_direct_order() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 14);
        bytes memory sigPlana = _sig(_digest(yo, o));
        vm.prank(keeper); vm.expectRevert(bytes("bad sig"));
        _yo().executeOrderDirect(o, false, _comprar(1 ether), sigPlana, 0);
    }

    /// unknown kinds (> 3) and kinds on the wrong side (0 / 1 are buys, 2 / 3 sells) are refused
    function test_kind_desconocido_o_del_otro_lado_se_rechaza() public {
        _tener(1000e18);
        _falla(_orden(false, 0, 10000, 0.00098e18, 4, 16), _vender(), "kind");
        _falla(_orden(false, 0, 10000, 0.00098e18, 255, 16), _vender(), "kind");
        _falla(_orden(false, 0, 10000, 0.00098e18, 0, 16), _vender(), "kind");
        _falla(_orden(true, 1 ether, 0, 990e18, 2, 16), _comprar(1 ether), "kind");
        assertFalse(_yo().orderUsed(16));
        _ejec(_orden(false, 0, 10000, 0.00098e18, 2, 16), _vender(), 0);
        assertEq(tok.balanceOf(yo), 0);
    }

    // ---------------------------------------------------------------- referrers, route fee and fee settings
    function test_referidos_en_directa() public {
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 20);
        o.ref1 = address(0xAAA1); o.ref2 = address(0xAAA2);
        _ejec(o, _comprar(1 ether), 0);
        uint256 fee = uint256(1 ether) * 90 / 9910;
        uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000;
        assertEq(vault.balanceOf(address(0xAAA1)) + vault.balanceOf(address(0xAAA2)), ref);
        assertEq(tes.balance, fee - ref);
    }

    function test_fee_en_la_ruta_directa() public {
        CurveWithFee cf = new CurveWithFee(tok, P, tes); tok.setCurve(address(cf));
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 980e18, 0, 21);
        GiwaDelegate.SignedCall[] memory c = _l1(_c(address(cf), 1 ether, abi.encodeCall(CurveWithFee.buy, (1, yo)), 0));
        bytes memory sig = _sig(_digestD(yo, o, true, c));
        vm.prank(keeper); _yo().executeOrderDirect(o, true, c, sig, 0);
        assertEq(tes.balance, 0.01 ether);                                                 // only the route's fee: no double fee
        assertEq(yo.balance, 9 ether);
        // the same with a route that does NOT pay: it reverts
        tok.setCurve(address(curva));
        o.nonce = 22;
        c = _comprar(1 ether);
        sig = _sig(_digestD(yo, o, true, c));
        vm.prank(keeper); vm.expectRevert(bytes("route fee"));
        _yo().executeOrderDirect(o, true, c, sig, 0);
    }

    function test_comision_mas_baja_y_tesoreria_nueva() public {
        ks.setFees(50, 40); ks.setTreasury(address(0x7E51));
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 23);
        _ejec(o, _comprar(1 ether), 0);
        uint256 fee = uint256(1 ether) * 50 / 9950;
        assertEq(address(0x7E51).balance, fee); assertEq(tes.balance, 0);
        // with no fee at all
        ks.setFees(0, 0);
        o.nonce = 24; uint256 b = yo.balance;
        _ejec(o, _comprar(1 ether), 0);
        assertEq(b - yo.balance, 1 ether); assertEq(address(0x7E51).balance, fee);
    }

    function test_descuento_de_la_wallet_en_orden_y_execute() public {
        address[] memory w = new address[](1); w[0] = yo;
        ks.setDiscounts(w, 5000);
        (, uint16 b, ) = _yo().feeConfig(); assertEq(b, 50, "the wallet's own fee");
        GiwaDelegate.Order memory o = _orden(true, 1 ether, 0, 990e18, 0, 30);
        _ejec(o, _comprar(1 ether), 0);
        assertEq(tes.balance, uint256(1 ether) * 50 / 9950);
    }
}
