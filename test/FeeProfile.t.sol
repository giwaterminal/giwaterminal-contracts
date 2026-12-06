// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRouter.sol";
import "../src/GiwaRefVault.sol";
import "../src/GiwaDelegate.sol";
import "./MocksV3.sol";

/// Fee profile per wallet (GiwaKeepers 2.0): discount · referral share (0 = all to the treasury, more for a partner) ·
/// cashback credited in the SAME trade to the wallet's own cashback address in the vault. forge test --match-contract FeeProfileTest
contract FeeProfileTest is Test {
    GiwaKeepers ks; GiwaRouter r; GiwaRefVault vault; GiwaDelegate del; MWeth2 weth; MTok2 meme; PoolV3Mock pWM;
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
        pWM = new PoolV3Mock(address(weth), address(meme), 1000, 1);
        vm.deal(address(this), 1000 ether);
        weth.deposit{value: 200 ether}(); weth.transfer(address(pWM), 100 ether);
        meme.mint(address(pWM), 1_000_000e18);
        yo = vm.addr(pk); vm.deal(yo, 10 ether);
        vm.signAndAttachDelegation(address(del), pk);
    }

    function _uno(address a) internal pure returns (address[] memory l) { l = new address[](1); l[0] = a; }
    function _p() internal view returns (GiwaRouter.Hop[] memory p) { p = new GiwaRouter.Hop[](1); p[0] = GiwaRouter.Hop(address(pWM), 3, address(weth), address(meme)); }
    function _swap(uint256 v, address r1, address r2) internal returns (bytes memory) {
        return abi.encodeCall(GiwaRouter.swap, (_p(), v, 1, yo, false, r1, r2, T + 60));
    }
    /// a buy from the wallet itself (its own fee profile: the router sees msg.sender = the wallet)
    function _comprar(uint256 v, address r1, address r2) internal {
        vm.prank(yo); (bool ok, bytes memory e) = address(r).call{value: v}(_swap(v, r1, r2));
        if (!ok) assembly { revert(add(e, 32), mload(e)) }
    }

    // ---------------------------------------------------------------- the profile itself
    function test_por_defecto_igual_que_siempre() public view {
        (address t, uint16 b, uint16 rb, uint16 sh, address to, uint16 c) = ks.feeFor(yo);
        assertEq(t, tes); assertEq(b, 100); assertEq(rb, 90); assertEq(sh, 2800); assertEq(to, address(0)); assertEq(c, 0);
    }

    function test_nunca_mas_del_100_por_ciento() public {
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setRefShare(_uno(yo), 9000);
        vm.expectRevert(bytes("over 100 %")); ks.setCashbackBps(_uno(yo), 2000);
        ks.setCashbackBps(_uno(yo), 1000);
        vm.expectRevert(bytes("over 100 %")); ks.setRefShare(_uno(yo), 9500);
        // back to the default 28 % would exceed 100 % with a 90 % cashback: refused too
        ks.setRefShare(_uno(yo), 0); ks.setCashbackBps(_uno(yo), 9000);
        vm.expectRevert(bytes("over 100 %")); ks.resetRefShare(_uno(yo));
    }

    function test_la_direccion_de_cashback_la_elige_la_wallet() public {
        vm.prank(yo); vm.expectRevert(bytes("bad cashback address")); ks.setCashbackTo(yo);
        vm.prank(yo); vm.expectRevert(bytes("bad cashback address")); ks.setCashbackTo(tes);
        vm.prank(yo); ks.setCashbackTo(cb);
        assertEq(ks.cashbackTo(yo), cb);
        ks.setCashbackBps(_uno(yo), 2000);
        (, , , , address to, uint16 c) = ks.feeFor(yo); assertEq(to, cb); assertEq(c, 2000);
        // without an address chosen by the wallet there is no cashback, whatever share was set
        ks.setCashbackBps(_uno(address(0x1234)), 2000);
        (, , , , to, c) = ks.feeFor(address(0x1234)); assertEq(to, address(0)); assertEq(c, 0);
        // the fee manager can set shares, never addresses
        ks.setFeeManager(address(0xFEE1));
        vm.prank(address(0xFEE1)); ks.setCashbackBps(_uno(yo), 3000);
        vm.prank(address(0xFEE1)); ks.setRefShare(_uno(yo), 0);
        vm.prank(address(0xBAD)); vm.expectRevert(bytes("not fee manager")); ks.setCashbackBps(_uno(yo), 1);
    }

    // ---------------------------------------------------------------- GiwaRouter
    function test_router_cashback_en_el_mismo_trade() public {
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setCashbackBps(_uno(yo), 3000);                                     // 30 % of the fee back
        _comprar(1 ether, address(0), address(0));
        assertEq(vault.balanceOf(cb), 0.003 ether); assertEq(tes.balance, 0.007 ether);
        // with referrers: 0.9 % → 25 % + 3 % to them, 30 % cashback, the rest to the treasury
        _comprar(1 ether, ref1, ref2);
        uint256 fee = 0.009 ether; uint256 ref = fee * 2500 / 10000 + fee * 300 / 10000; uint256 c = fee * 3000 / 10000;
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), ref);
        assertEq(vault.balanceOf(cb), 0.003 ether + c);
        assertEq(tes.balance, 0.007 ether + fee - ref - c);
    }

    function test_router_sin_referidos_todo_a_tesoreria_y_socio() public {
        ks.setRefShare(_uno(yo), 0);
        _comprar(1 ether, ref1, address(0));
        assertEq(vault.balanceOf(ref1), 0); assertEq(tes.balance, 0.009 ether, "no referral payout: all to the treasury");
        ks.setRefShare(_uno(yo), 4000);                                         // a partner: 40 % of the fee
        _comprar(1 ether, ref1, ref2);
        uint256 fee = 0.009 ether; uint256 den = 2800 * 10000;
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), (fee * 4000 * 2500) / den + (fee * 4000 * 300) / den);
        ks.resetRefShare(_uno(yo));
        assertEq(ks.refShareOf(yo), 2800);
    }

    // ---------------------------------------------------------------- GiwaDelegate: execute and a signed 24/7 order
    function test_execute_con_cashback_y_sin_referidos() public {
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setCashbackBps(_uno(yo), 5000); ks.setRefShare(_uno(yo), 0);
        // a launchpad-like call measured by the wallet (fee on the ETH that went out): here, a plain transfer out
        GiwaDelegate.Call[] memory c = new GiwaDelegate.Call[](1); c[0] = GiwaDelegate.Call(address(0xD00D), 0.99 ether, "");
        vm.prank(yo); GiwaDelegate(payable(yo)).execute(c, address(0), true, 0.99 ether, ref1, address(0));
        uint256 fee = uint256(0.99 ether) * 90 / 9910;
        assertEq(vault.balanceOf(ref1), 0);
        assertEq(vault.balanceOf(cb), fee * 5000 / 10000);
        assertEq(tes.balance, fee - fee * 5000 / 10000);
    }

    function test_orden_directa_por_el_router_con_cashback() public {
        vm.prank(yo); ks.setCashbackTo(cb);
        ks.setCashbackBps(_uno(yo), 3000);
        GiwaDelegate.Order memory o = GiwaDelegate.Order({token: address(meme), buy: true, amount: 1 ether, bps: 0, minPrice: 900e18, maxGas: 0.002 ether,
            kind: 0, trigger: 1e15, deadline: uint40(T + 1 days), nonce: 1, ref1: address(0), ref2: address(0)});
        GiwaDelegate.SignedCall[] memory s = new GiwaDelegate.SignedCall[](1);
        s[0] = GiwaDelegate.SignedCall(address(r), 1 ether, _swap(1 ether, address(0), address(0)), 0);
        bytes32 h = GiwaDelegate(payable(yo)).hashDirectOrder(o, true, s);
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(pk, h);
        vm.prank(keeper); GiwaDelegate(payable(yo)).executeOrderDirect(o, true, s, abi.encodePacked(rr, ss, v), 0.001 ether);
        assertEq(vault.balanceOf(cb), 0.003 ether, "the router credited the cashback, the wallet checked it");
        assertEq(tes.balance, 0.007 ether);
        assertGt(meme.balanceOf(yo), 900e18);
    }
}
