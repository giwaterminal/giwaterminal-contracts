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

/// ERC-721 / ERC-1155 style operator approval.
contract NftMock {
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    function setApprovalForAll(address op, bool on) external { isApprovedForAll[msg.sender][op] = on; }
}

/// Permit2's approve(token, spender, amount, expiration).
contract Permit2Mock {
    struct A { uint160 amount; uint48 expiration; }
    mapping(address => mapping(address => mapping(address => A))) public allowance;
    function approve(address token, address spender, uint160 amount, uint48 expiration) external {
        allowance[msg.sender][token][spender] = A(amount, expiration == 0 ? uint48(block.timestamp) : expiration);
    }
}

/// Hands its tokens to whoever calls (an intermediate token the keeper does not list in `extra`).
contract Regala {
    MTok2 public t;
    constructor(MTok2 _t) { t = _t; }
    function give(uint256 v) external { t.transfer(msg.sender, v); }
}

/// A contract account with no receive and no generic call: only `retirar` (withdrawTo) and ERC-1271.
contract CuentaContrato {
    address public firmante;
    constructor(address f) { firmante = f; }
    function retirar(GiwaRefVault v, address to) external { v.withdrawTo(to); }
    function isValidSignature(bytes32 h, bytes calldata sig) external view returns (bytes4) {
        (bytes32 r, bytes32 s) = (bytes32(sig[0:32]), bytes32(sig[32:64]));
        return ecrecover(h, uint8(sig[64]), r, s) == firmante ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// Review findings (order lifetime, kinds, locked ETH, executor permissions, route fee, GiwaKeepers / GiwaOwned,
/// GiwaRefVault): forge test --match-contract HardeningTest
contract HardeningTest is Test {
    GiwaDelegate del; GiwaExecutor ex; GiwaKeepers ks; GiwaRefVault vault;
    MTok2 meme; CurvaMsgSender curva;
    address tes = address(0x7E50); address keeper = address(0xC0FFEE); address guardian = address(0x6A2D);
    address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant P = 1000e18;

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
    function _yo() internal view returns (GiwaDelegate) { return GiwaDelegate(payable(yo)); }
    function _compra(uint256 nonce) internal view returns (GiwaDelegate.Order memory o) {
        o = GiwaDelegate.Order({token: address(meme), buy: true, amount: 1 ether, bps: 0, minPrice: 900e18, maxGas: 0.002 ether,
            kind: 0, trigger: 1e15, deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    function _firmar(GiwaDelegate.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _yo().hashOrder(o));
        return abi.encodePacked(r, s, v);
    }
    function _st(address to, uint256 v, bytes memory d, uint256 patch) internal pure returns (GiwaExecutor.Step memory) { return GiwaExecutor.Step(to, v, d, patch); }
    function _patch(address asset, uint256 off) internal pure returns (uint256) { return (uint256(uint160(asset)) << 32) | (off + 1); }
    function _pasosCompra() internal view returns (GiwaExecutor.Step[] memory l) {
        l = new GiwaExecutor.Step[](1); l[0] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
    }
    function _ejec(GiwaDelegate.Order memory o, GiwaExecutor.Step[] memory st) internal {
        bytes memory sig = _firmar(o);
        vm.prank(keeper); _yo().executeOrder(o, sig, st, 0, new address[](0), false);
    }
    function _falla(GiwaDelegate.Order memory o, GiwaExecutor.Step[] memory st, bytes memory err) internal {
        bytes memory sig = _firmar(o);
        vm.prank(keeper); vm.expectRevert(err); _yo().executeOrder(o, sig, st, 0, new address[](0), false);
    }

    // ---------------------------------------------------------------- #9 order lifetime
    function test_plazo_maximo_de_la_orden() public {
        GiwaDelegate.Order memory o = _compra(1);
        o.deadline = uint40(block.timestamp + 30 days + 1);
        _falla(o, _pasosCompra(), "deadline too far");
        o.deadline = uint40(block.timestamp + 30 days);
        _ejec(o, _pasosCompra());
        assertEq(meme.balanceOf(yo), 1000e18);
        // an order signed with a far deadline is refused until it is within MAX_ORDER_TTL of expiring
        o = _compra(2); o.deadline = type(uint40).max;
        _falla(o, _pasosCompra(), "deadline too far");
        assertFalse(_yo().orderUsed(2));
    }

    function test_cancelar_todas_por_debajo_de_un_nonce() public {
        GiwaDelegate.Order memory a = _compra(5);
        GiwaDelegate.Order memory b = _compra(600);
        GiwaDelegate.Order memory c = _compra(1000);
        vm.expectRevert(bytes("only self")); _yo().cancelOrdersBelow(1000);
        vm.prank(yo); _yo().cancelOrdersBelow(1000);
        assertEq(_yo().minNonce(), 1000);
        assertTrue(_yo().orderUsed(5)); assertTrue(_yo().orderUsed(999)); assertFalse(_yo().orderUsed(1000));
        _falla(a, _pasosCompra(), "used");
        _falla(b, _pasosCompra(), "used");
        _ejec(c, _pasosCompra());
        assertTrue(_yo().orderUsed(1000));
        vm.prank(yo); vm.expectRevert(bytes("only up")); _yo().cancelOrdersBelow(1000);
        vm.prank(yo); vm.expectRevert(bytes("only up")); _yo().cancelOrdersBelow(10);
    }

    /// the floor is appended to the same ERC-7201 struct: slot ORDERS_SLOT + 1, the bitmap stays where it was
    function test_suelo_en_el_slot_siguiente() public {
        bytes32 base = keccak256(abi.encode(uint256(keccak256("giwa.delegate.orders")) - 1)) & ~bytes32(uint256(0xff));
        vm.prank(yo); _yo().cancelOrdersBelow(77);
        assertEq(uint256(vm.load(yo, bytes32(uint256(base) + 1))), 77);
        vm.prank(yo); _yo().cancelOrder(300);
        assertEq(uint256(vm.load(yo, keccak256(abi.encode(uint256(1), base)))), 1 << 44);
    }

    // ---------------------------------------------------------------- #10 kinds
    function test_kind_desconocido_y_lado_equivocado() public {
        GiwaDelegate.Order memory o = _compra(3);
        o.kind = 4; _falla(o, _pasosCompra(), "kind");
        o.kind = 2; _falla(o, _pasosCompra(), "kind");
        o.kind = 3; _falla(o, _pasosCompra(), "kind");
        o.kind = 1; o.trigger = 1e15; _ejec(o, _pasosCompra());
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    // ---------------------------------------------------------------- #13 ETH that would be locked
    function test_la_implementacion_rechaza_eth() public {
        vm.deal(address(this), 1 ether);
        (bool ok, ) = address(del).call{value: 1}("");
        assertFalse(ok, "receive");
        (ok, ) = address(del).call{value: 1}(hex"12345678");
        assertFalse(ok, "fallback");
        // a delegated wallet keeps accepting it
        (ok, ) = yo.call{value: 1}("");
        assertTrue(ok);
        (ok, ) = yo.call{value: 1}(hex"12345678");
        assertTrue(ok);
    }

    function test_el_ejecutor_solo_recibe_eth_durante_una_orden() public {
        vm.deal(address(this), 1 ether);
        (bool ok, ) = address(ex).call{value: 1}("");
        assertFalse(ok);
        // during a run the curve pays the executor with a 2300-gas transfer: still accepted
        meme.mint(yo, 1000e18);
        GiwaDelegate.Order memory o = GiwaDelegate.Order({token: address(meme), buy: false, amount: 0, bps: 10000, minPrice: 0.0009e18,
            maxGas: 0, kind: 2, trigger: 0, deadline: uint40(block.timestamp + 1 days), nonce: 9, ref1: address(0), ref2: address(0)});
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(meme), 0, abi.encodeCall(MTok2.approve, (address(curva), type(uint256).max)), 0);
        st[1] = _st(address(curva), 0, abi.encodeCall(CurvaMsgSender.sell, (0)), _patch(address(meme), 4));
        _ejec(o, st);
        assertEq(meme.balanceOf(yo), 0);
        assertEq(address(ex).balance, 0);
    }

    // ---------------------------------------------------------------- #8 permissions and leftovers in the executor
    function test_ejecutor_revoca_todo_permiso_y_barre_tokens_no_listados() public {
        MTok2 mid = new MTok2(); Regala reg = new Regala(mid); mid.mint(address(reg), 50e18);
        NftMock nft = new NftMock(); Permit2Mock p2 = new Permit2Mock();
        address sp = address(0x5BE);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](5);
        st[0] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        st[1] = _st(address(reg), 0, abi.encodeCall(Regala.give, (50e18)), 0);
        // approve with extra trailing calldata (100 bytes, not 68): still revoked
        st[2] = _st(address(mid), 0, abi.encodePacked(abi.encodeCall(MTok2.approve, (sp, type(uint256).max)), bytes32(uint256(7))), 0);
        st[3] = _st(address(nft), 0, abi.encodeCall(NftMock.setApprovalForAll, (sp, true)), 0);
        st[4] = _st(address(p2), 0, abi.encodeCall(Permit2Mock.approve, (address(mid), sp, type(uint160).max, type(uint48).max)), 0);
        _ejec(_compra(11), st);
        assertEq(meme.balanceOf(yo), 1000e18);
        assertEq(mid.allowance(address(ex), sp), 0, "approve revoked");
        assertFalse(nft.isApprovedForAll(address(ex), sp), "operator revoked");
        (uint160 amt, uint48 exp) = p2.allowance(address(ex), address(mid), sp);
        assertEq(amt, 0, "permit2 amount"); assertEq(exp, block.timestamp, "permit2 expires now");
        assertEq(mid.balanceOf(address(ex)), 0, "nothing left in the executor");
        assertEq(mid.balanceOf(yo), 50e18, "the unlisted intermediate token reached the wallet");
    }

    /// a token that rejects approve(…, 0) still doesn't break the order (the revoke is best effort)
    function test_ejecutor_token_que_rechaza_revocar() public {
        TokRaro raro = new TokRaro();
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](2);
        st[0] = _st(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0);
        st[1] = _st(address(raro), 0, abi.encodeCall(TokRaro.approve, (address(0x5BE), 1)), 0);
        _ejec(_compra(12), st);
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    // ---------------------------------------------------------------- #2 route fee: the signed referrers must be paid
    function _routerPar() internal returns (GiwaRouter r, MWeth2 weth, PairV2Mock par) {
        weth = new MWeth2(); par = new PairV2Mock(address(weth), address(meme), 30);
        vm.deal(address(weth), 100 ether); weth.mint(address(par), 100 ether); meme.mint(address(par), 100_000e18); par.sync();
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, feeCfg(tes), address(vault));
    }
    function _pasoRouter(GiwaRouter r, MWeth2 weth, PairV2Mock par, address a1, address a2) internal view returns (GiwaExecutor.Step[] memory st) {
        GiwaRouter.Hop[] memory h = new GiwaRouter.Hop[](1); h[0] = GiwaRouter.Hop(address(par), 2, address(weth), address(meme));
        st = new GiwaExecutor.Step[](1);
        st[0] = _st(address(r), type(uint256).max, abi.encodeCall(GiwaRouter.swap, (h, 0, 1, address(ex), false, a1, a2, block.timestamp + 60)), _patch(address(0), 36));
    }
    function _ejecRuta(GiwaDelegate.Order memory o, GiwaExecutor.Step[] memory st, bool ok) internal {
        bytes memory sig = _firmar(o);
        vm.prank(keeper);
        if (!ok) vm.expectRevert(bytes("route fee"));
        _yo().executeOrder(o, sig, st, 0, new address[](0), true);
    }

    function test_ruta_sin_los_referidos_firmados_revierte() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        GiwaDelegate.Order memory o = _compra(40); o.ref1 = ref1; o.ref2 = ref2;
        // the keeper leaves both out: the whole (higher, no-referrer) fee goes to the treasury
        _ejecRuta(o, _pasoRouter(r, weth, par, address(0), address(0)), false);
        // the keeper drops only level 2
        _ejecRuta(o, _pasoRouter(r, weth, par, ref1, address(0)), false);
        assertEq(vault.balanceOf(ref1), 0); assertEq(tes.balance, 0);
        assertFalse(_yo().orderUsed(40));
        // with the signed referrers it passes and each one is paid
        _ejecRuta(o, _pasoRouter(r, weth, par, ref1, ref2), true);
        uint256 fee = uint256(1 ether) * 90 / 10000;
        uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000;
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), ref);
        assertEq(tes.balance, fee - ref);
    }

    /// a wallet whose referral share is 0 owes its referrers nothing: the route may leave them out
    function test_ruta_con_parte_de_referidos_cero() public {
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        address[] memory w = new address[](1); w[0] = yo;
        ks.setRefShare(w, 0);
        GiwaDelegate.Order memory o = _compra(41); o.ref1 = ref1;
        _ejecRuta(o, _pasoRouter(r, weth, par, address(0), address(0)), true);
        assertGt(tes.balance, 0);
    }

    function testFuzz_ruta_con_referidos_firmados_pasa(uint96 amt, bool conRef2) public {
        uint256 a = bound(uint256(amt), 1e12, 3 ether);
        (GiwaRouter r, MWeth2 weth, PairV2Mock par) = _routerPar();
        GiwaDelegate.Order memory o = _compra(42); o.amount = a; o.ref1 = ref1; if (conRef2) o.ref2 = ref2;
        _ejecRuta(o, _pasoRouter(r, weth, par, ref1, conRef2 ? ref2 : address(0)), true);
        assertGt(meme.balanceOf(yo), 0);
    }

    // ---------------------------------------------------------------- #1 / #17 GiwaKeepers and GiwaOwned
    function test_keepers_direcciones_cero_y_ejecutores() public {
        vm.expectRevert(bytes("zero manager")); ks.setFeeManager(address(0));
        ks.setFeeManager(address(0xFEE1));
        vm.prank(guardian); ks.revokeFeeManager();
        assertEq(ks.feeManager(), address(0));
        vm.expectRevert(bytes("zero executor")); ks.setExecutor(address(0), true);
        vm.expectRevert(bytes("not a contract")); ks.setExecutor(address(0x1234), true);
        ks.setExecutor(address(ex), true);
        assertTrue(ks.isExecutor(address(ex)));
        vm.etch(keeper, hex"00");
        vm.expectRevert(bytes("bad executor")); ks.setExecutor(keeper, true);
        vm.expectRevert(bytes("zero owner")); ks.transferOwnership(address(0));
        vm.expectRevert(bytes("zero guardian")); ks.setGuardian(address(0));
        // the guardian may step down on its own
        vm.prank(guardian); ks.removeGuardian();
        assertEq(ks.guardian(), address(0));
        vm.prank(guardian); vm.expectRevert(bytes("not owner/guardian")); ks.revokeKeeper(keeper);
    }

    function test_parte_de_referidos_de_0_a_100() public {
        address[] memory w = new address[](1); w[0] = yo;
        ks.setRefShare(w, 0);
        assertEq(ks.refShareOf(yo), 0);
        ks.setRefShare(w, 10000);
        assertEq(ks.refShareOf(yo), 10000);
        vm.expectRevert(bytes("bad referral share")); ks.setRefShare(w, 10001);
        ks.resetRefShare(w);
        assertEq(ks.refShareOf(yo), 2800);
    }

    // ---------------------------------------------------------------- #4 / #5 / #6 GiwaRefVault
    function test_boveda_dominio_sigue_al_chain_id() public {
        bytes32 d0 = vault.DOMAIN_SEPARATOR();
        bytes32 th = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
        assertEq(d0, keccak256(abi.encode(th, keccak256("GIWA Terminal Rewards"), keccak256("1"), block.chainid, address(vault))));
        uint256 id = block.chainid;
        vm.chainId(id + 1);
        bytes32 d1 = vault.DOMAIN_SEPARATOR();
        assertTrue(d1 != d0);
        assertEq(d1, keccak256(abi.encode(th, keccak256("GIWA Terminal Rewards"), keccak256("1"), id + 1, address(vault))));
        vm.chainId(id);
        assertEq(vault.DOMAIN_SEPARATOR(), d0);
    }

    /// a signature for the old chain id is useless after a fork
    function test_boveda_firma_de_otra_cadena_no_sirve() public {
        uint256 pkC = 0xC0C0; address cuenta = vm.addr(pkC);
        vm.deal(address(this), 1 ether);
        vault.pay{value: 0.01 ether}(cuenta, address(0));
        uint256 dl = block.timestamp + 1 hours;
        bytes32 h = keccak256(abi.encode(vault.CLAIM_TYPEHASH(), cuenta, address(0xBEEF), 0, dl));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pkC, keccak256(abi.encodePacked(hex"1901", vault.DOMAIN_SEPARATOR(), h)));
        vm.chainId(block.chainid + 1);
        vm.expectRevert(bytes("bad signature")); vault.claimTo(cuenta, address(0xBEEF), dl, v, r, s);
    }

    function test_boveda_withdrawTo_sin_minimo_y_desde_un_contrato() public {
        CuentaContrato cc = new CuentaContrato(address(0));
        vm.deal(address(this), 1 ether);
        vault.pay{value: 0.0005 ether}(address(cc), address(0));
        // the contract has no receive: claim() can never pay it
        vm.prank(address(cc)); vm.expectRevert(bytes("below minimum")); vault.claim();
        vm.expectRevert(bytes("bad to")); cc.retirar(vault, address(0));
        cc.retirar(vault, address(0xBEEF));
        assertEq(address(0xBEEF).balance, 0.0005 ether, "below minClaim and to another address");
        assertEq(vault.balanceOf(address(cc)), 0);
        assertEq(vault.totalOwed(), 0);
        vm.expectRevert(bytes("nothing to claim")); cc.retirar(vault, address(0xBEEF));
    }

    function test_boveda_claimTo_con_erc1271() public {
        uint256 pkF = 0xF1F1; CuentaContrato cc = new CuentaContrato(vm.addr(pkF));
        vm.deal(address(this), 1 ether);
        vault.pay{value: 0.01 ether}(address(cc), address(0));
        uint256 dl = block.timestamp + 1 hours;
        bytes32 h = keccak256(abi.encode(vault.CLAIM_TYPEHASH(), address(cc), address(0xBEEF), 0, dl));
        bytes32 dg = keccak256(abi.encodePacked(hex"1901", vault.DOMAIN_SEPARATOR(), h));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, dg);
        vm.expectRevert(bytes("bad signature")); vault.claimTo(address(cc), address(0xBEEF), dl, v, r, s);
        (v, r, s) = vm.sign(pkF, dg);
        vault.claimTo(address(cc), address(0xBEEF), dl, v, r, s);
        assertEq(address(0xBEEF).balance, 0.01 ether);
        assertEq(vault.nonces(address(cc)), 1);
    }
}
