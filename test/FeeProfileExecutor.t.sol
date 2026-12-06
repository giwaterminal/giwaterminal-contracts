// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRouter.sol";
import "../src/GiwaRefVault.sol";
import "../src/GiwaDelegate.sol";
import "./MocksV3.sol";

/// GiwaKeepers 2.1 · GiwaExecutor 1.1 · GiwaRouter 3.2 · GiwaDelegate 3.3:
/// - a 24/7 order through the router pays the WALLET's fee profile when its executor is registered (default otherwise);
/// - no cashback to a referrer of the same trade (router and wallet), so such orders no longer revert;
/// - the treasury can never be a keeper; a cashback address that became the treasury earns nothing.
/// forge test --match-contract FeeProfileExecutorTest
contract FeeProfileExecutorTest is Test {
    GiwaKeepers ks; GiwaRouter r; GiwaRefVault vault; GiwaDelegate del; GiwaExecutor ex; MWeth2 weth; MTok2 meme; PoolV3Mock pWM;
    address tes = address(0x7E50); address guardian = address(0x6A2D); address keeper = address(0xC0FFEE);
    address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2); address cb = address(0xCA5B);
    uint256 pk = 0xA11CE; address yo;
    uint256 constant T = 1_800_000_000;

    function setUp() public {
        vm.warp(T);
        address[] memory k = new address[](1); k[0] = keeper;
        ks = new GiwaKeepers(address(this), guardian, k, tes);
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        weth = new MWeth2(); meme = new MTok2();
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, address(ks), address(vault));
        del = new GiwaDelegate(address(vault), address(ks));
        ex = del.executor();
        pWM = new PoolV3Mock(address(weth), address(meme), 1000, 1);
        vm.deal(address(this), 1000 ether);
        weth.deposit{value: 200 ether}(); weth.transfer(address(pWM), 100 ether);
        meme.mint(address(pWM), 1_000_000e18);
        yo = vm.addr(pk); vm.deal(yo, 10 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }

    function _uno(address a) internal pure returns (address[] memory l) { l = new address[](1); l[0] = a; }
    function _p() internal view returns (GiwaRouter.Hop[] memory p) { p = new GiwaRouter.Hop[](1); p[0] = GiwaRouter.Hop(address(pWM), 3, address(weth), address(meme)); }
    function _patch(address asset, uint256 off) internal pure returns (uint256) { return (uint256(uint160(asset)) << 32) | (off + 1); }

    function _orden(uint256 nonce, address r1, address r2) internal pure returns (GiwaDelegate.Order memory) {
        return GiwaDelegate.Order({token: address(0), buy: true, amount: 1 ether, bps: 0, minPrice: 900e18, maxGas: 0.002 ether,
            kind: 0, trigger: 1e15, deadline: uint40(T + 1 days), nonce: nonce, ref1: r1, ref2: r2});
    }

    /// a signed 24/7 buy run by the keeper: the executor calls GiwaRouter (feeInRoute), the output goes to the executor
    function _orden247(uint256 nonce, address r1, address r2) internal {
        GiwaDelegate.Order memory o = _orden(nonce, r1, r2); o.token = address(meme);
        GiwaExecutor.Step[] memory st = new GiwaExecutor.Step[](1);
        st[0] = GiwaExecutor.Step(address(r), type(uint256).max,
            abi.encodeCall(GiwaRouter.swap, (_p(), 0, 1, address(ex), false, r1, r2, T + 60)), _patch(address(0), 36));
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(pk, GiwaDelegate(payable(yo)).hashOrder(o));
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrder(o, abi.encodePacked(rr, ss, v), st, 0, new address[](0), true);
    }

    // ---------------------------------------------------------------- Keepers 2.1
    function test_versiones() public view {
        assertEq(ks.VERSION(), "2.1.0"); assertEq(r.VERSION(), "3.2.0"); assertEq(del.VERSION(), "3.3.0"); assertEq(ex.VERSION(), "1.1.0");
    }

    function test_la_tesoreria_nunca_es_keeper() public {
        vm.expectRevert(bytes("keeper is the treasury")); ks.setKeeper(tes, true);
        ks.setKeeper(tes, false);                                               // removing is always allowed
        vm.expectRevert(bytes("treasury is a keeper")); ks.setTreasury(keeper);
    }

    function test_cashback_a_la_tesoreria_no_cuenta() public {
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setCashbackBps(_uno(yo), 3000);
        (, , , , address to, uint16 c) = ks.feeFor(yo); assertEq(to, cb); assertEq(c, 3000);
        ks.setTreasury(cb);                                                     // the cashback address became the treasury
        (, , , , to, c) = ks.feeFor(yo); assertEq(to, address(0)); assertEq(c, 0);
    }

    function test_registro_de_executors() public {
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("not owner")); ks.setExecutor(address(ex), true);
        vm.expectRevert(bytes("not a contract")); ks.setExecutor(address(0x1234), true);
        ks.setExecutor(address(ex), true); assertTrue(ks.isExecutor(address(ex)));
        vm.prank(guardian); ks.revokeExecutor(address(ex)); assertFalse(ks.isExecutor(address(ex)));
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("not owner/guardian")); ks.revokeExecutor(address(ex));
    }

    function test_wallet_del_executor_fuera_de_una_orden_es_cero() public view {
        assertEq(ex.wallet(), address(0));
    }

    // ---------------------------------------------------------------- a 24/7 order through the router
    function test_orden_247_sin_registro_paga_el_fee_por_defecto() public {
        ks.setDiscounts(_uno(yo), 5000);                                        // 50 % off for this wallet
        _orden247(1, address(0), address(0));
        assertEq(tes.balance, 0.01 ether, "executor not registered: the router charges the default 1 %");
        assertGt(meme.balanceOf(yo), 900e18);
    }

    function test_orden_247_con_registro_paga_el_perfil_de_la_wallet() public {
        ks.setExecutor(address(ex), true);
        ks.setDiscounts(_uno(yo), 5000);
        _orden247(1, address(0), address(0));
        assertEq(tes.balance, 0.005 ether, "registered executor: the wallet's 50 % discount applies");
        assertEq(yo.balance, 9 ether);
    }

    function test_orden_247_con_registro_cashback_y_referidos() public {
        ks.setExecutor(address(ex), true);
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setCashbackBps(_uno(yo), 2000);
        _orden247(1, ref1, ref2);
        uint256 fee = 0.009 ether; uint256 den = 2800 * 10000;
        uint256 ref = (fee * 2800 * 2500) / den + (fee * 2800 * 300) / den; uint256 c = fee * 2000 / 10000;
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), ref);
        assertEq(vault.balanceOf(cb), c, "the wallet's cashback, paid by the router in the order");
        assertEq(tes.balance, fee - ref - c);
    }

    // ---------------------------------------------------------------- cashback address == a referrer of the trade
    function test_router_sin_cashback_al_referido_del_mismo_trade() public {
        vm.prank(yo); ks.setCashbackTo(ref1);
        ks.setCashbackBps(_uno(yo), 3000);
        vm.prank(yo); r.swap{value: 1 ether}(_p(), 1 ether, 1, yo, false, ref1, address(0), T + 60);
        uint256 fee = 0.009 ether;
        assertEq(vault.balanceOf(ref1), (fee * 2800 * 2500) / (2800 * 10000), "only the referral, no cashback on top");
        assertEq(tes.balance, fee - vault.balanceOf(ref1));
    }

    function test_orden_directa_con_cashback_al_referido_ya_no_revierte() public {
        vm.prank(yo); ks.setCashbackTo(ref1);
        ks.setCashbackBps(_uno(yo), 3000);
        GiwaDelegate.Order memory o = _orden(7, ref1, address(0)); o.token = address(meme);
        GiwaDelegate.SignedCall[] memory s = new GiwaDelegate.SignedCall[](1);
        s[0] = GiwaDelegate.SignedCall(address(r), 1 ether, abi.encodeCall(GiwaRouter.swap, (_p(), 1 ether, 1, yo, false, ref1, address(0), T + 60)), 0);
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(pk, GiwaDelegate(payable(yo)).hashDirectOrder(o, true, s));
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrderDirect(o, true, s, abi.encodePacked(rr, ss, v), 0.001 ether);
        uint256 fee = 0.009 ether;
        assertEq(vault.balanceOf(ref1), (fee * 2800 * 2500) / (2800 * 10000));
        assertGt(meme.balanceOf(yo), 900e18);
    }

    function test_execute_sin_cashback_al_referido() public {
        vm.prank(yo); ks.setCashbackTo(ref1);
        ks.setCashbackBps(_uno(yo), 5000);
        GiwaDelegate.Call[] memory c = new GiwaDelegate.Call[](1); c[0] = GiwaDelegate.Call(address(0xD00D), 0.99 ether, "");
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(c, address(0), true, 0.99 ether, ref1, address(0));
        uint256 fee = uint256(0.99 ether) * 90 / 9910;
        uint256 ref = (fee * 2800 * 2500) / (2800 * 10000);
        assertEq(vault.balanceOf(ref1), ref, "referral only");
        assertEq(tes.balance, fee - ref);
    }
}
