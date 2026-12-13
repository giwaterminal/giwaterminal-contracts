// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaRefVault.sol";

contract LadronBoveda {
    GiwaRefVault v; uint256 veces;
    constructor(GiwaRefVault _v) { v = _v; }
    function atacar() external { v.claim(); }
    receive() external payable { if (veces++ < 3) { try v.claim() {} catch {} } }
}
contract ForzarEth { constructor() payable {} function morir(address a) external { selfdestruct(payable(a)); } }

/// GiwaRefVault (sin pausa, dueño en dos pasos, guardián): forge test --match-contract RefVaultTest
contract RefVaultTest is Test {
    GiwaRefVault v;
    address dueno = address(0xD0E);
    address trader = address(0x7A);
    address n1 = address(0x11);
    address n2 = address(0x22);
    address guardian = address(0x6A);

    function setUp() public {
        v = new GiwaRefVault(dueno, guardian, 0.01 ether);
        vm.deal(trader, 100 ether);
        vm.deal(n1, 0); vm.deal(n2, 0); vm.deal(dueno, 0);              // en un fork estas direcciones tienen polvo
    }

    function test_reparte_n1_n2() public {
        vm.prank(trader); v.pay{value: 0.028 ether}(n1, n2);
        assertEq(v.balanceOf(n1), 0.025 ether);
        assertEq(v.balanceOf(n2), 0.003 ether);
        assertEq(v.totalOwed(), 0.028 ether);
        assertEq(address(v).balance, 0.028 ether);
    }
    function test_sin_n2_todo_a_n1() public {
        vm.prank(trader); v.pay{value: 1 ether}(n1, address(0));
        assertEq(v.balanceOf(n1), 1 ether);
    }
    function test_redondeo_no_pierde_wei() public {
        vm.prank(trader); v.pay{value: 1234567}(n1, n2);
        assertEq(v.balanceOf(n1) + v.balanceOf(n2), 1234567);
        assertEq(v.totalOwed(), address(v).balance);
    }
    function test_no_autorreferido() public {
        vm.prank(trader); vm.expectRevert("bad referrer"); v.pay{value: 1 ether}(trader, address(0));
        vm.prank(trader); vm.expectRevert("bad referrer"); v.pay{value: 1 ether}(n1, trader);
        vm.prank(trader); vm.expectRevert("bad referrer"); v.pay{value: 1 ether}(n1, n1);
        vm.prank(trader); vm.expectRevert("bad referrer"); v.pay{value: 1 ether}(address(0), n2);
    }
    function test_minimo_para_reclamar() public {
        vm.prank(trader); v.pay{value: 0.005 ether}(n1, address(0));
        vm.prank(n1); vm.expectRevert("below minimum"); v.claim();
        vm.prank(trader); v.pay{value: 0.005 ether}(n1, address(0));
        uint256 antes = n1.balance;
        vm.prank(n1); v.claim();
        assertEq(n1.balance - antes, 0.01 ether);
        assertEq(v.balanceOf(n1), 0);
        assertEq(v.totalOwed(), 0);
        assertEq(v.earned(n1), 0.01 ether);
    }
    function test_nada_que_reclamar() public {
        vm.prank(n1); vm.expectRevert("nothing to claim"); v.claim();
    }
    function test_emergencia_sin_minimo() public {
        vm.prank(trader); v.pay{value: 0.001 ether}(n1, address(0));
        vm.prank(n1); vm.expectRevert("not owner/guardian"); v.setEmergency(true);
        vm.prank(dueno); v.setEmergency(true);
        vm.prank(n1); v.claim();
        assertEq(n1.balance, 0.001 ether);
    }
    /// no hay pausa; pay() nunca se puede apagar.
    function test_sin_pausa() public {
        (bool ok, ) = address(v).call(abi.encodeWithSignature("setPaused(bool)", true));
        assertFalse(ok);
        (ok, ) = address(v).call(abi.encodeWithSignature("paused()"));
        assertFalse(ok);
        vm.prank(trader); v.pay{value: 0.02 ether}(n1, address(0));
        assertEq(v.balanceOf(n1), 0.02 ether);
    }
    /// El guardián sólo puede ENCENDER la emergencia; apagarla y lo demás es del dueño.
    function test_guardian_solo_desescala() public {
        vm.prank(guardian); v.setEmergency(true);
        assertTrue(v.emergency());
        vm.prank(guardian); vm.expectRevert("not owner"); v.setEmergency(false);
        vm.prank(guardian); vm.expectRevert("not owner"); v.setMinClaim(0);
        vm.prank(guardian); vm.expectRevert("not owner"); v.sweepExcess(guardian);
        vm.prank(guardian); vm.expectRevert("not owner"); v.transferOwnership(guardian);
        vm.prank(guardian); vm.expectRevert("not owner"); v.setGuardian(trader);
        vm.prank(dueno); v.setEmergency(false);
        assertFalse(v.emergency());
        vm.prank(dueno); vm.expectRevert("zero guardian"); v.setGuardian(address(0));
        vm.prank(dueno); v.removeGuardian();
        assertEq(v.guardian(), address(0));
        vm.prank(guardian); vm.expectRevert("not owner/guardian"); v.setEmergency(true);
    }
    function test_dueno_no_puede_sacar_saldos() public {
        vm.prank(trader); v.pay{value: 5 ether}(n1, n2);
        vm.prank(dueno); vm.expectRevert("no excess"); v.sweepExcess(dueno);
        assertEq(address(v).balance, 5 ether);
    }
    function test_rescata_solo_lo_forzado() public {
        vm.prank(trader); v.pay{value: 1 ether}(n1, address(0));
        ForzarEth f = new ForzarEth{value: 0.3 ether}(); f.morir(address(v));
        vm.prank(dueno); v.sweepExcess(dueno);
        assertEq(dueno.balance, 0.3 ether);
        assertEq(address(v).balance, 1 ether);
        vm.prank(n1); v.claim();
        assertEq(n1.balance, 1 ether);
    }
    function test_no_acepta_eth_suelto() public {
        vm.prank(trader); (bool ok, ) = address(v).call{value: 1 ether}(""); assertFalse(ok);
    }
    function test_reentrada_bloqueada() public {
        LadronBoveda l = new LadronBoveda(v);
        vm.prank(trader); v.pay{value: 0.05 ether}(address(l), address(0));
        vm.prank(trader); v.pay{value: 0.05 ether}(n1, address(0));
        l.atacar();
        assertEq(address(l).balance, 0.05 ether);
        assertEq(address(v).balance, 0.05 ether);
        assertEq(v.totalOwed(), 0.05 ether);
    }
    /// Dos pasos: proponer no cambia nada; sólo el propuesto acepta.
    function test_propiedad_dos_pasos() public {
        vm.prank(trader); vm.expectRevert("not owner"); v.transferOwnership(trader);
        vm.prank(dueno); v.transferOwnership(n2);
        assertEq(v.owner(), dueno); assertEq(v.pendingOwner(), n2);
        vm.prank(trader); vm.expectRevert("not pending owner"); v.acceptOwnership();
        vm.prank(n2); v.acceptOwnership();
        assertEq(v.owner(), n2); assertEq(v.pendingOwner(), address(0));
        vm.prank(dueno); vm.expectRevert("not owner"); v.setMinClaim(0);
        vm.prank(n2); vm.expectRevert("zero owner"); v.transferOwnership(address(0));
        // cancelar una propuesta tiene su propia función
        vm.prank(n2); v.transferOwnership(trader);
        vm.prank(trader); vm.expectRevert("not owner"); v.cancelOwnershipTransfer();
        vm.prank(n2); v.cancelOwnershipTransfer();
        assertEq(v.pendingOwner(), address(0));
        vm.prank(trader); vm.expectRevert("not pending owner"); v.acceptOwnership();
        vm.prank(address(0)); vm.expectRevert("not pending owner"); v.acceptOwnership();
    }
    function test_minimo_ajustable_con_tope() public {
        vm.prank(trader); vm.expectRevert("not owner"); v.setMinClaim(0);
        vm.prank(dueno); vm.expectRevert("min too high"); v.setMinClaim(0.02 ether);
        vm.prank(dueno); v.setMinClaim(0.001 ether);
        vm.prank(trader); v.pay{value: 0.001 ether}(n1, address(0));
        vm.prank(n1); v.claim();
        assertEq(n1.balance, 0.001 ether);
        vm.expectRevert("min too high"); new GiwaRefVault(dueno, guardian, 1 ether);
    }
    function testFuzz_reparto(uint96 monto, bool conN2) public {
        vm.assume(monto > 0);
        vm.deal(trader, monto);
        vm.prank(trader); v.pay{value: monto}(n1, conN2 ? n2 : address(0));
        assertEq(v.balanceOf(n1) + v.balanceOf(n2), monto);
        assertEq(v.totalOwed(), address(v).balance);
    }

    // ---- saldo por CUENTA: la cuenta firma a qué wallet pagar ----
    uint256 pkCuenta = 0xA11CE;
    function _firma(address cuenta, address to, uint256 nonce, uint256 deadline, uint256 pk) internal view returns (uint8 v_, bytes32 r, bytes32 s_) {
        bytes32 h = keccak256(abi.encode(v.CLAIM_TYPEHASH(), cuenta, to, nonce, deadline));
        (v_, r, s_) = vm.sign(pk, keccak256(abi.encodePacked(hex"1901", v.DOMAIN_SEPARATOR(), h)));
    }
    function test_claimTo_paga_a_la_principal() public {
        address cuenta = vm.addr(pkCuenta); address principal = address(0xBEEF); address relayer = address(0x999);
        vm.prank(trader); v.pay{value: 0.02 ether}(cuenta, address(0));
        (uint8 a, bytes32 b, bytes32 c) = _firma(cuenta, principal, 0, block.timestamp + 1 hours, pkCuenta);
        vm.prank(relayer); v.claimTo(cuenta, principal, block.timestamp + 1 hours, a, b, c);
        assertEq(principal.balance, 0.02 ether);
        assertEq(v.balanceOf(cuenta), 0);
        assertEq(v.earned(cuenta), 0.02 ether);
        assertEq(v.totalOwed(), 0);
        assertEq(v.nonces(cuenta), 1);
    }
    function test_claimTo_no_se_reusa_la_firma() public {
        address cuenta = vm.addr(pkCuenta); address principal = address(0xBEEF);
        vm.prank(trader); v.pay{value: 0.02 ether}(cuenta, address(0));
        (uint8 a, bytes32 b, bytes32 c) = _firma(cuenta, principal, 0, block.timestamp + 1 hours, pkCuenta);
        v.claimTo(cuenta, principal, block.timestamp + 1 hours, a, b, c);
        vm.prank(trader); v.pay{value: 0.02 ether}(cuenta, address(0));
        vm.expectRevert("bad signature"); v.claimTo(cuenta, principal, block.timestamp + 1 hours, a, b, c);
    }
    function test_claimTo_nadie_cambia_el_destino() public {
        address cuenta = vm.addr(pkCuenta); address principal = address(0xBEEF);
        vm.prank(trader); v.pay{value: 0.02 ether}(cuenta, address(0));
        (uint8 a, bytes32 b, bytes32 c) = _firma(cuenta, principal, 0, block.timestamp + 1 hours, pkCuenta);
        vm.expectRevert("bad signature"); v.claimTo(cuenta, trader, block.timestamp + 1 hours, a, b, c);
        (a, b, c) = _firma(cuenta, trader, 0, block.timestamp + 1 hours, 0xBAD);
        vm.expectRevert("bad signature"); v.claimTo(cuenta, trader, block.timestamp + 1 hours, a, b, c);
        vm.expectRevert("bad signature"); v.claimTo(address(0), trader, block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
        assertEq(v.balanceOf(cuenta), 0.02 ether);
    }
    function test_claimTo_vencida_y_minimo() public {
        address cuenta = vm.addr(pkCuenta); address principal = address(0xBEEF);
        vm.prank(trader); v.pay{value: 0.005 ether}(cuenta, address(0));
        (uint8 a, bytes32 b, bytes32 c) = _firma(cuenta, principal, 0, block.timestamp + 1 hours, pkCuenta);
        vm.expectRevert("below minimum"); v.claimTo(cuenta, principal, block.timestamp + 1 hours, a, b, c);
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert("expired"); v.claimTo(cuenta, principal, block.timestamp - 1 hours, a, b, c);
        vm.prank(dueno); v.setEmergency(true);
        (a, b, c) = _firma(cuenta, principal, 0, block.timestamp + 1 hours, pkCuenta);
        v.claimTo(cuenta, principal, block.timestamp + 1 hours, a, b, c);
        assertEq(principal.balance, 0.005 ether);
    }

    /// Rewards with two boxes (2026-11-26): the same account has a referrals address and a cashback address in this SAME
    /// vault. Each one has its own balance, its own lifetime total (earned), its own minimum and its own claim to the ★ wallet
    function test_referidos_y_cashback_por_separado() public {
        uint256 pkRef = 0xA11CE; uint256 pkCash = 0xCA5B; address ref = vm.addr(pkRef); address cash = vm.addr(pkCash);
        address estrella = address(0x5A5A); address cashback = address(0xCB);
        vm.prank(dueno); v.setMinClaim(0.005 ether);
        vm.prank(trader); v.pay{value: 0.006 ether}(ref, address(0));              // a referral share
        vm.deal(cashback, 1 ether);
        vm.prank(cashback); v.pay{value: 0.007 ether}(cash, address(0));           // cashback, sent by the cashback wallet
        assertEq(v.balanceOf(ref), 0.006 ether); assertEq(v.balanceOf(cash), 0.007 ether);
        uint256 dl = block.timestamp + 1 hours;
        (uint8 a, bytes32 b, bytes32 c) = _firma(cash, estrella, v.nonces(cash), dl, pkCash);
        v.claimTo(cash, estrella, dl, a, b, c);                                     // only the cashback box
        assertEq(estrella.balance, 0.007 ether);
        assertEq(v.balanceOf(cash), 0); assertEq(v.balanceOf(ref), 0.006 ether, "the referrals box is untouched");
        assertEq(v.earned(cash), 0.007 ether); assertEq(v.earned(ref), 0.006 ether, "lifetime totals stay apart");
        (a, b, c) = _firma(ref, estrella, v.nonces(ref), dl, pkRef);
        v.claimTo(ref, estrella, dl, a, b, c);
        assertEq(estrella.balance, 0.013 ether);
        // each box has its own minimum: 0.004 of cashback alone can't be claimed yet
        vm.prank(cashback); v.pay{value: 0.004 ether}(cash, address(0));
        (a, b, c) = _firma(cash, estrella, v.nonces(cash), dl, pkCash);
        vm.expectRevert(bytes("below minimum")); v.claimTo(cash, estrella, dl, a, b, c);
    }
}
