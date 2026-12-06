// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRouter.sol";
import "../src/GiwaRefVault.sol";
import "./MocksV3.sol";

/// GiwaKeepers 2.0 fee settings: the owner can lower the fee (never above 1 %) and move the treasury; GiwaRouter follows
contract FeeConfigTest is Test {
    GiwaKeepers ks; GiwaRouter r; GiwaRefVault vault; MWeth2 weth; MTok2 meme; PoolV3Mock pWM;
    address tes = address(0x7E50); address guardian = address(0x6A2D); address keeper = address(0xC0FFEE);
    address victima = address(0xB0B); address ref1 = address(0xBEEF1);
    uint256 constant T = 1_800_000_000;

    function setUp() public {
        vm.warp(T);
        address[] memory k = new address[](1); k[0] = keeper;
        ks = new GiwaKeepers(address(this), guardian, k, tes);
        weth = new MWeth2(); meme = new MTok2();
        vault = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, address(ks), address(vault));
        pWM = new PoolV3Mock(address(weth), address(meme), 1000, 1);
        vm.deal(address(this), 1000 ether);
        weth.deposit{value: 200 ether}(); weth.transfer(address(pWM), 100 ether);
        meme.mint(address(pWM), 1_000_000e18);
        vm.deal(victima, 100 ether);
    }

    function _p() internal view returns (GiwaRouter.Hop[] memory p) { p = new GiwaRouter.Hop[](1); p[0] = GiwaRouter.Hop(address(pWM), 3, address(weth), address(meme)); }
    function _buy(uint256 v, address r1) internal { vm.prank(victima); r.swap{value: v}(_p(), v, 1, victima, false, r1, address(0), T + 60); }

    function test_valores_iniciales() public view {
        (address t, uint16 b, uint16 rb) = ks.feeConfig();
        assertEq(t, tes); assertEq(b, 100); assertEq(rb, 90);
        assertEq(r.treasury(), tes); assertEq(r.FEE_BPS(), 100); assertEq(r.FEE_REF_BPS(), 90);
        assertEq(ks.VERSION(), "2.1.0"); assertEq(r.VERSION(), "3.2.0");
    }

    function test_nunca_mas_del_1_por_ciento() public {
        vm.expectRevert(bytes("bad fee")); ks.setFees(101, 90);
        vm.expectRevert(bytes("bad fee")); ks.setFees(50, 60);                // with a referrer never more than without
        vm.expectRevert(bytes("bad fee")); ks.setFees(type(uint16).max, 0);
        ks.setFees(100, 100); ks.setFees(0, 0); ks.setFees(75, 60);
        (, uint16 b, uint16 rb) = ks.feeConfig(); assertEq(b, 75); assertEq(rb, 60);
    }

    function test_solo_el_dueno() public {
        vm.prank(guardian); vm.expectRevert(bytes("not owner")); ks.setFees(50, 40);
        vm.prank(guardian); vm.expectRevert(bytes("not owner")); ks.setTreasury(address(0x1234));
        vm.prank(keeper); vm.expectRevert(bytes("not owner")); ks.setFees(0, 0);
        vm.prank(guardian); ks.revokeKeeper(keeper);                         // the guardian can still only de-escalate
        assertFalse(ks.isKeeper(keeper));
    }

    function test_tesoreria_valida() public {
        vm.expectRevert(bytes("bad treasury")); ks.setTreasury(address(0));
        vm.expectRevert(bytes("bad treasury")); ks.setTreasury(address(ks));
        vm.expectRevert(bytes("treasury is a keeper")); ks.setTreasury(keeper);
        vm.expectEmit(true, true, false, false, address(ks)); emit GiwaKeepers.TreasuryChanged(tes, address(0x7E51));
        ks.setTreasury(address(0x7E51));
        assertEq(r.treasury(), address(0x7E51));
    }

    function test_router_cobra_lo_configurado() public {
        _buy(1 ether, address(0));
        assertEq(tes.balance, 0.01 ether);
        ks.setFees(50, 40); ks.setTreasury(address(0x7E51));
        _buy(1 ether, address(0));
        assertEq(address(0x7E51).balance, 0.005 ether);
        _buy(1 ether, ref1);                                                  // 0.4 % with a referrer: 25 % of it to the vault
        uint256 fee = 0.004 ether;
        assertEq(vault.balanceOf(ref1), fee * 2500 / 10000);
        assertEq(address(0x7E51).balance, 0.005 ether + fee - fee * 2500 / 10000);
        (uint256 out, uint256 qf) = r.quoteSwap(_p(), 1 ether, true, false, false);
        assertEq(qf, 0.005 ether); assertGt(out, 0);
    }

    function test_router_sin_comision() public {
        ks.setFees(0, 0);
        uint256 antes = meme.balanceOf(victima);
        _buy(1 ether, ref1);
        assertEq(tes.balance, 0); assertEq(vault.balanceOf(ref1), 0);
        assertEq(meme.balanceOf(victima) - antes, 1000e18);
    }

    function test_constructores_exigen_config() public {
        address[] memory w = new address[](1); w[0] = address(weth);
        vm.expectRevert(bytes("bad config")); new GiwaRouter(w, address(0x1234), address(vault));
        vm.expectRevert(bytes("bad treasury")); new GiwaKeepers(address(this), address(0), new address[](0), address(0));
    }

    // ---- per-wallet discounts (levels, promos): owner or fee manager; only lower the fee
    function test_descuento_por_wallet_en_el_router() public {
        address[] memory w = new address[](1); w[0] = victima;
        ks.setDiscounts(w, 5000);                                           // 50 % off: 0.5 % / 0.45 %
        (, uint16 b, uint16 rb, , , ) = ks.feeFor(victima); assertEq(b, 50); assertEq(rb, 45);
        (, b, , , , ) = ks.feeFor(address(0x1234)); assertEq(b, 100, "others pay the normal fee");
        _buy(1 ether, address(0));
        assertEq(tes.balance, 0.005 ether);
        vm.prank(victima); (, uint256 qf) = r.quoteSwap(_p(), 1 ether, true, false, false);
        assertEq(qf, 0.005 ether, "the quote from that wallet shows its own fee");
        ks.setDiscounts(w, 10000);                                          // free
        uint256 t0 = tes.balance; _buy(1 ether, address(0)); assertEq(tes.balance, t0);
        ks.setDiscounts(w, 0);                                              // back to normal
        _buy(1 ether, address(0)); assertEq(tes.balance, t0 + 0.01 ether);
    }

    function test_fee_manager_solo_baja_y_el_guardian_lo_saca() public {
        address m = address(0xFEE1);
        address[] memory w = new address[](1); w[0] = victima;
        vm.prank(m); vm.expectRevert(bytes("not fee manager")); ks.setDiscounts(w, 1000);
        vm.prank(guardian); vm.expectRevert(bytes("not owner")); ks.setFeeManager(m);
        ks.setFeeManager(m);
        vm.prank(m); ks.setDiscounts(w, 2500);
        assertEq(ks.discountBps(victima), 2500);
        vm.prank(m); vm.expectRevert(bytes("bad discount")); ks.setDiscounts(w, 10001);
        vm.prank(m); vm.expectRevert(bytes("not owner")); ks.setFees(100, 90);   // it can't touch the fee itself
        vm.prank(m); vm.expectRevert(bytes("not owner")); ks.setTreasury(m);
        vm.prank(guardian); ks.revokeFeeManager();
        vm.prank(m); vm.expectRevert(bytes("not fee manager")); ks.setDiscounts(w, 10000);
        address[] memory mucho = new address[](501);
        vm.expectRevert(bytes("too many")); ks.setDiscounts(mucho, 1);
    }
}
