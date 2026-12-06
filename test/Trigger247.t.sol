// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaDelegate.sol";
import "../src/GiwaExecutor.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRefVault.sol";
import "./MocksOrders.sol";

/// Auditoría D-1 / I-7: stop loss (kind 3) y compra al subir (kind 1) atados al trigger firmado (±5 %, sin oráculo) y el
/// ejecutor nunca como referidor. forge test --match-contract Trigger247Test
/// Unidades: trigger = wei por unidad CRUDA del token × 1e18 (como minPrice de la venta). La curva de prueba da 1000 tokens
/// por ETH → 1e15 wei por 1e18 unidades → trigger del precio de mercado = 1e15.
contract Trigger247Test is Test {
    GiwaDelegate del; GiwaExecutor ex; GiwaKeepers ks; GiwaRefVault vault;
    MTok2 meme; CurvaMsgSender curva;
    address tes = address(0x7E50); address keeper = address(0xC0FFEE);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant P = 1000e18;
    uint256 constant MERCADO = 1e15;              // el precio de la curva en unidades de trigger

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

    function _orden(bool buy, uint8 kind, uint256 trigger, uint256 nonce) internal view returns (GiwaDelegate.Order memory o) {
        o = GiwaDelegate.Order({token: address(meme), buy: buy, amount: buy ? 1 ether : 0, bps: buy ? 0 : 10000,
            minPrice: buy ? 900e18 : 0.0009e18, maxGas: 0.002 ether, kind: kind, trigger: trigger,
            deadline: uint40(block.timestamp + 1 days), nonce: nonce, ref1: address(0), ref2: address(0)});
    }
    function _firmar(GiwaDelegate.Order memory o) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, GiwaDelegate(payable(yo)).hashOrder(o));
        return abi.encodePacked(r, s, v);
    }
    function _pasos(bool buy) internal view returns (GiwaExecutor.Step[] memory l) {
        if (buy) { l = new GiwaExecutor.Step[](1); l[0] = GiwaExecutor.Step(address(curva), type(uint256).max, abi.encodeCall(CurvaMsgSender.buy, ()), 0); return l; }
        l = new GiwaExecutor.Step[](2);
        l[0] = GiwaExecutor.Step(address(meme), 0, abi.encodeCall(MTok2.approve, (address(curva), type(uint256).max)), 0);
        l[1] = GiwaExecutor.Step(address(curva), 0, abi.encodeCall(CurvaMsgSender.sell, (0)), (uint256(uint160(address(meme))) << 32) | 5);
    }
    function _ejec(GiwaDelegate.Order memory o) internal {
        bytes memory sig = _firmar(o); GiwaExecutor.Step[] memory st = _pasos(o.buy);    // (hashOrder is an external call: before the prank)
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, sig, st, 0, new address[](0), false);
    }
    function _ejecMal(GiwaDelegate.Order memory o, string memory err) internal {
        bytes memory sig = _firmar(o); GiwaExecutor.Step[] memory st = _pasos(o.buy);
        vm.prank(keeper); vm.expectRevert(bytes(err)); GiwaDelegate(payable(yo)).executeOrder(o, sig, st, 0, new address[](0), false);
    }

    function test_constante() public view { assertEq(del.TRIGGER_TOL_BPS(), 500); }

    /// stop loss: el mercado (1e15) está en el stop o hasta 5 % por encima → se ejecuta
    function test_stop_loss_dispara_dentro_de_la_tolerancia() public {
        meme.mint(yo, 1000e18);
        _ejec(_orden(false, 3, MERCADO, 1));                                    // justo en el stop
        assertEq(meme.balanceOf(yo), 0);
        meme.mint(yo, 1000e18);
        _ejec(_orden(false, 3, MERCADO * 10000 / 10500 + 1, 2));                // el mercado ~5 % por encima del stop
        assertEq(meme.balanceOf(yo), 0);
        meme.mint(yo, 1000e18);
        _ejec(_orden(false, 3, MERCADO * 2, 3));                                // el mercado ya cayó muy por debajo
        assertEq(meme.balanceOf(yo), 0);
    }

    /// stop loss con el mercado MÁS del 5 % por encima del stop (keeper que lo dispara antes de tiempo) → revierte
    function test_stop_loss_revierte_fuera_de_la_tolerancia() public {
        meme.mint(yo, 1000e18);
        _ejecMal(_orden(false, 3, MERCADO * 10000 / 10500 - 1e9, 1), "trigger");
        _ejecMal(_orden(false, 3, MERCADO / 2, 1), "trigger");
        assertEq(meme.balanceOf(yo), 1000e18, "nada se vendio");
        assertFalse(GiwaDelegate(payable(yo)).orderUsed(1), "un intento fallido no quema el nonce");
        // el take profit (kind 2) no tiene esa guarda: vende igual con el mismo trigger
        _ejec(_orden(false, 2, MERCADO / 2, 1));
        assertEq(meme.balanceOf(yo), 0);
    }

    /// compra al subir: lo pagado por unidad (1e15) ≥ trigger − 5 % → se ejecuta
    function test_compra_al_subir_dispara_dentro_de_la_tolerancia() public {
        _ejec(_orden(true, 1, MERCADO, 1));
        assertEq(meme.balanceOf(yo), 1000e18);
        _ejec(_orden(true, 1, MERCADO * 10000 / 9500, 2));                     // el mercado 5 % por debajo del objetivo
        assertEq(meme.balanceOf(yo), 2000e18);
        _ejec(_orden(true, 1, MERCADO / 3, 3));                                 // ya subió muy por encima
        assertEq(meme.balanceOf(yo), 3000e18);
    }

    /// compra al subir con el mercado MÁS del 5 % por debajo del objetivo → revierte (no se compra antes de que suba)
    function test_compra_al_subir_revierte_fuera_de_la_tolerancia() public {
        uint256 antes = yo.balance;
        _ejecMal(_orden(true, 1, MERCADO * 10000 / 9500 + 1e12, 1), "trigger");
        _ejecMal(_orden(true, 1, MERCADO * 2, 1), "trigger");
        assertEq(yo.balance, antes); assertEq(meme.balanceOf(yo), 0);
        // el limit buy (kind 0) no tiene esa guarda
        _ejec(_orden(true, 0, MERCADO * 2, 1));
        assertEq(meme.balanceOf(yo), 1000e18);
    }

    /// el trigger se lee en unidades crudas: un token de 6 decimales a 0,001 ETH por token entero = 1e15 × 1e12
    function test_unidades_crudas() public pure {
        uint256 weiPorTokenEntero = 1e15; uint8 dec = 6;
        uint256 trigger = weiPorTokenEntero * 1e18 / (10 ** dec);
        assertEq(trigger, 1e27);
        assertEq(trigger * (10 ** dec) / 1e18, weiPorTokenEntero);
    }

    /// I-7: el ejecutor nunca es referidor (lo acreditado a su nombre lo reclamaría otra orden)
    function test_ejecutor_no_es_referidor() public {
        GiwaDelegate.Order memory o = _orden(true, 0, MERCADO, 1);
        o.ref1 = address(ex);
        _ejecMal(o, "bad referrer");
        o.ref1 = address(0xBEEF1); o.ref2 = address(ex);
        _ejecMal(o, "bad referrer");
    }
}
