// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaDelegate.sol";
import "../src/GiwaRefVault.sol";
import "../src/GiwaKeepers.sol";
import "./MocksV3.sol";

/// "Launchpad" de juguete: compra 1000 MEME por ETH y recompra a 1/1000.
contract PadJuguete {
    MTok2 public t;
    constructor(MTok2 _t) { t = _t; }
    function buy() external payable { t.mint(msg.sender, msg.value * 1000); }
    function sell(uint256 amt) external { t.transferFrom(msg.sender, address(this), amt); payable(msg.sender).transfer(amt / 1000); }
    receive() external payable {}
}

/// Delegate v2 sin fork (EIP-7702 con el cheatcode de Foundry): forge test --match-contract DelegateExecuteTest
contract DelegateExecuteTest is Test {
    GiwaDelegate del; GiwaRefVault vault; GiwaKeepers ks; MTok2 meme; PadJuguete pad;
    address tes = address(0x7E50); address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2);
    uint256 pk = 0xA11CE; address yo;

    function setUp() public {
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        ks = new GiwaKeepers(address(this), address(0), new address[](0), tes);
        del = new GiwaDelegate(address(vault), address(ks));
        meme = new MTok2(); pad = new PadJuguete(meme); vm.deal(address(pad), 10 ether);
        yo = vm.addr(pk);
        vm.deal(yo, 1 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }
    function _c(address to, uint256 v, bytes memory d) internal pure returns (GiwaDelegate.Call memory) { return GiwaDelegate.Call(to, v, d); }
    function _uno(GiwaDelegate.Call memory a) internal pure returns (GiwaDelegate.Call[] memory l) { l = new GiwaDelegate.Call[](1); l[0] = a; }
    function _dos(GiwaDelegate.Call memory a, GiwaDelegate.Call memory b) internal pure returns (GiwaDelegate.Call[] memory l) { l = new GiwaDelegate.Call[](2); l[0] = a; l[1] = b; }
    function _sig(uint256 k, bytes32 h) internal pure returns (bytes memory) { (uint8 v, bytes32 r, bytes32 s) = vm.sign(k, h); return abi.encodePacked(r, s, v); }

    function test_delegado() public view { assertEq(yo.code, abi.encodePacked(hex"ef0100", address(del))); }

    function test_compra_y_venta_con_ref() public {
        uint256 net = 0.000991 ether;                                                     // 0,9%: total 0.001
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, ref1, ref2);
        uint256 fee = net * 90 / 9910;
        assertEq(vault.balanceOf(ref1), fee * 2500 / 10000); assertEq(vault.balanceOf(ref2), fee * 300 / 10000);
        assertEq(tes.balance, fee - fee * 2500 / 10000 - fee * 300 / 10000);
        uint256 got = meme.balanceOf(yo); assertEq(got, net * 1000);
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(
            _dos(_c(address(meme), 0, abi.encodeCall(MTok2.approve, (address(pad), got))), _c(address(pad), 0, abi.encodeCall(PadJuguete.sell, (got)))),
            address(0), false, net * 99 / 100, address(0), address(0));
        assertEq(meme.balanceOf(yo), 0);
    }
    /// 3.2: the fee comes from GiwaKeepers (lowered to 0.5 % / 0.4 %, new treasury); 0 = no fee at all
    function test_comision_configurable() public {
        ks.setFees(50, 40); ks.setTreasury(address(0x7E51));
        uint256 net = 0.000995 ether;
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, address(0), address(0));
        assertEq(address(0x7E51).balance, net * 50 / 9950); assertEq(tes.balance, 0);
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, ref1, address(0));
        uint256 fee = net * 40 / 9960;
        assertEq(vault.balanceOf(ref1), fee * 2500 / 10000);
        ks.setFees(0, 0);
        uint256 b0 = yo.balance;
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, address(0), address(0));
        assertEq(b0 - yo.balance, net);
        assertEq(del.treasury(), address(0x7E51));
    }
    /// minMoved real: un launchpad que "no hace nada" (o devuelve casi nada) revierte acá.
    function test_min_moved_real() public {
        vm.prank(yo); vm.expectRevert(bytes("too little"));
        GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), 1, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, 0.0009 ether, address(0), address(0));
    }
    function test_solo_la_wallet() public {
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("only self"));
        GiwaDelegate(payable(yo)).execute(_uno(_c(address(0xBAD), 0.5 ether, "")), address(0), true, 0, address(0), address(0));
        assertEq(yo.balance, 1 ether);
    }
    /// fallback payable: pagos con datos y llamadas desconocidas no revierten (como en una EOA).
    function test_fallback_acepta_pagos_con_datos() public {
        vm.deal(address(this), 1 ether);
        (bool ok, ) = yo.call{value: 0.1 ether}(hex"deadbeef01"); assertTrue(ok);
        (ok, ) = yo.call(abi.encodeWithSignature("algoQueNoExiste(uint256)", 7)); assertTrue(ok);
        (ok, ) = yo.call{value: 1}(""); assertTrue(ok);
        assertEq(yo.balance, 1.1 ether + 1);
    }
    /// ERC-1271: válida sólo con la llave de la propia wallet, s bajo, 65 bytes.
    function test_erc1271() public {
        bytes32 h = keccak256("mensaje");
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, _sig(pk, h)), bytes4(0x1626ba7e));
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, _sig(0xB0B, h)), bytes4(0xffffffff));          // otra llave
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(keccak256("otro"), _sig(pk, h)), bytes4(0xffffffff));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, h);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory maleable = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, maleable), bytes4(0xffffffff));                // s alto
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, abi.encodePacked(r, s)), bytes4(0xffffffff));   // 64 bytes
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, abi.encodePacked(r, s, uint8(1))), bytes4(0xffffffff));
        assertEq(GiwaDelegate(payable(yo)).isValidSignature(h, new bytes(65)), bytes4(0xffffffff));            // firmante 0
        // el contrato en sí (sin delegar) no valida nada de nadie
        assertEq(del.isValidSignature(h, _sig(pk, h)), bytes4(0xffffffff));
        assertTrue(GiwaDelegate(payable(yo)).supportsInterface(0x1626ba7e));
    }
    /// Sin almacenamiento: la wallet no queda con estado del delegate.
    function test_sin_storage() public {
        test_compra_y_venta_con_ref();
        for (uint256 i; i < 8; i++) assertEq(vm.load(yo, bytes32(i)), bytes32(0));
    }
    /// Bóveda que rechaza: el fee entero a la tesorería y evento RefSkipped.
    function test_ref_skipped() public {
        GiwaDelegate d2 = new GiwaDelegate(address(new VaultRechaza()), address(ks));
        uint256 pk2 = 0xB0B0; address w = vm.addr(pk2); vm.deal(w, 1 ether);
        vm.signAndAttachDelegation(address(d2), pk2);
        uint256 net = 0.000991 ether; uint256 fee = net * 90 / 9910;
        vm.expectEmit(true, true, false, true, w);
        emit GiwaDelegate.RefSkipped(ref1, ref2, fee * 2500 / 10000 + fee * 300 / 10000);
        vm.prank(w); GiwaDelegate(payable(w)).execute(_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, ref1, ref2);
        assertEq(tes.balance, fee);
    }
    /// Con cualquier límite de gas: revierte o acredita al referidor; nunca lo salta.
    function test_gas_justo_no_salta_al_referidor() public {
        uint256 net = 0.000991 ether;
        bytes memory data = abi.encodeCall(GiwaDelegate.execute,
            (_uno(_c(address(pad), net, abi.encodeCall(PadJuguete.buy, ()))), address(0), true, net, address(0xF1), address(0xF2)));
        uint256 oks;
        for (uint256 g = 100_000; g <= 600_000; g += 2_000) {
            uint256 snap = vm.snapshotState();
            vm.prank(yo);
            (bool ok, ) = yo.call{gas: g}(data);
            if (ok) { oks++; assertGt(vault.balanceOf(address(0xF1)), 0, "paso sin acreditar"); }
            vm.revertToState(snap);
        }
        assertGt(oks, 0);
    }
    /// fee in a token with a referrer: referrers can't be paid in tokens, so no discount: the full 1% goes to the treasury.
    function test_fee_en_token_con_ref_cobra_el_1() public {
        uint256 v = 0.001 ether;
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(_uno(_c(address(pad), v, abi.encodeCall(PadJuguete.buy, ()))), address(meme), false, 1, ref1, ref2);
        uint256 moved = v * 1000; uint256 fee = moved * 100 / 10000;
        assertEq(meme.balanceOf(tes), fee);
        assertEq(meme.balanceOf(yo), moved - fee);
        assertEq(vault.balanceOf(ref1), 0); assertEq(vault.balanceOf(ref2), 0);
    }
    function test_constructor() public {
        vm.expectRevert(bytes("bad treasury")); new GiwaKeepers(address(this), address(0), new address[](0), address(0));
        vm.expectRevert(bytes("zero")); new GiwaDelegate(address(0x1234), address(ks));
        vm.expectRevert(bytes("zero")); new GiwaDelegate(address(vault), address(0x1234));
    }
}
