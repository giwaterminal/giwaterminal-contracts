// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRouter.sol";
import "../src/GiwaRefVault.sol";
import "./MocksV2.sol";

/// GiwaRouter core paths (no fork): V2/V3 buys and sells with the platform fee, token → token with the fee in ETH mid-route
/// or in the input token, checks (deadline, slippage, referrers, wrapper), leftovers and sweep, callback guard, quotes.
/// forge test --match-contract RouterCoreTest
contract RouterCoreTest is Test {
    GiwaKeepers ks; GiwaRouter r; GiwaRefVault vault; MWeth2 weth; MTok2 meme; MTok2 usd;
    PairV2Mock pWM; PairV2Mock pUW; PairV2Mock pUM; PoolV3Mock v3;
    address tes = address(0x7E50); address yo = address(0xA11CE); address ref1 = address(0xBEEF1); address ref2 = address(0xBEEF2);
    uint256 constant T = 1_800_000_000;

    function setUp() public {
        vm.warp(T);
        ks = new GiwaKeepers(address(this), address(0), new address[](0), tes);
        vault = new GiwaRefVault(address(this), address(0), 0);
        weth = new MWeth2(); meme = new MTok2(); usd = new MTok2();
        address[] memory w = new address[](1); w[0] = address(weth);
        r = new GiwaRouter(w, address(ks), address(vault));
        vm.deal(address(weth), 1000 ether);
        pWM = _par(address(weth), address(meme), 100 ether, 100_000e18);
        pUW = _par(address(usd), address(weth), 300_000e18, 100 ether);
        pUM = _par(address(usd), address(meme), 300_000e18, 100_000e18);
        v3 = new PoolV3Mock(address(weth), address(meme), 1000, 1);
        weth.mint(address(v3), 100 ether); meme.mint(address(v3), 1_000_000e18);
        vm.deal(yo, 100 ether);
        meme.mint(yo, 10_000e18); usd.mint(yo, 10_000e18); weth.mint(yo, 10 ether);
        vm.startPrank(yo);
        meme.approve(address(r), type(uint256).max); usd.approve(address(r), type(uint256).max); weth.approve(address(r), type(uint256).max);
        vm.stopPrank();
    }

    function _par(address a, address b, uint256 x, uint256 y) internal returns (PairV2Mock p) {
        p = new PairV2Mock(a, b, 30); MTok2(a).mint(address(p), x); MTok2(b).mint(address(p), y); p.sync();
    }
    function _h(address pool, uint8 k, address i, address o) internal pure returns (GiwaRouter.Hop memory) { return GiwaRouter.Hop(pool, k, i, o); }
    function _uno(GiwaRouter.Hop memory a) internal pure returns (GiwaRouter.Hop[] memory p) { p = new GiwaRouter.Hop[](1); p[0] = a; }
    function _dos(GiwaRouter.Hop memory a, GiwaRouter.Hop memory b) internal pure returns (GiwaRouter.Hop[] memory p) { p = new GiwaRouter.Hop[](2); p[0] = a; p[1] = b; }
    function _v2out(uint256 i, uint256 rIn, uint256 rOut) internal pure returns (uint256) { uint256 f = i * 9970; return (f * rOut) / (rIn * 10000 + f); }

    // ---------------------------------------------------------------- buys and sells
    function test_compra_v2_con_eth_fee_1_por_ciento() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(weth), address(meme)));
        (uint256 q, uint256 qf) = r.quoteSwap(p, 1 ether, true, false, false);
        vm.prank(yo); uint256 out = r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, address(0), address(0), T + 60);
        assertEq(tes.balance, 0.01 ether); assertEq(qf, 0.01 ether);
        assertEq(out, _v2out(0.99 ether, 100 ether, 100_000e18)); assertEq(out, q, "quoteSwap == swap");
        assertEq(meme.balanceOf(yo), 10_000e18 + out);
    }

    function test_venta_v2_a_eth_fee_sobre_el_eth() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(meme), address(weth)));
        uint256 bruto = _v2out(1000e18, 100_000e18, 100 ether);
        uint256 e0 = yo.balance;
        vm.prank(yo); uint256 out = r.swap(p, 1000e18, 1, yo, true, address(0), address(0), T + 60);
        assertEq(out, bruto - bruto / 100); assertEq(yo.balance - e0, out); assertEq(tes.balance, bruto / 100);
    }

    function test_compra_v3_con_referidos() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(v3), 3, address(weth), address(meme)));
        vm.prank(yo); uint256 out = r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, ref1, ref2, T + 60);
        uint256 fee = 0.009 ether; uint256 den = 2800 * 10000;
        uint256 a1 = (fee * 2800 * 2500) / den; uint256 a2 = (fee * 2800 * 300) / den;
        assertEq(out, (1 ether - fee) * 1000);
        assertEq(vault.balanceOf(ref1) + vault.balanceOf(ref2), a1 + a2);
        assertEq(tes.balance, fee - a1 - a2);
    }

    function test_token_a_token_por_weth_fee_en_eth_a_mitad() public {
        GiwaRouter.Hop[] memory p = _dos(_h(address(pUW), 2, address(usd), address(weth)), _h(address(pWM), 2, address(weth), address(meme)));
        uint256 mid = _v2out(3000e18, 300_000e18, 100 ether); uint256 fee = mid / 100;
        (uint256 q, uint256 qf) = r.quoteSwap(p, 3000e18, false, false, false);
        vm.prank(yo); uint256 out = r.swap(p, 3000e18, 1, yo, false, address(0), address(0), T + 60);
        assertEq(tes.balance, fee); assertEq(qf, fee);
        assertEq(out, _v2out(mid - fee, 100 ether, 100_000e18)); assertEq(out, q);
    }

    function test_token_a_token_sin_weth_fee_en_el_token_de_entrada() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(pUM), 2, address(usd), address(meme)));
        vm.prank(yo); r.swap(p, 1000e18, 1, yo, false, ref1, address(0), T + 60);
        assertEq(usd.balanceOf(tes), 10e18, "full 1 % in the input token, no referrers"); assertEq(vault.balanceOf(ref1), 0);
    }

    function test_weth_como_token_de_entrada() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(weth), address(meme)));
        vm.prank(yo); r.swap(p, 1 ether, 1, yo, false, address(0), address(0), T + 60);
        assertEq(tes.balance, 0.01 ether, "the WETH fee is unwrapped to ETH"); assertEq(weth.balanceOf(yo), 9 ether);
    }

    // ---------------------------------------------------------------- checks
    function test_validaciones() public {
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(weth), address(meme)));
        vm.startPrank(yo);
        vm.expectRevert(bytes("expired")); r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, address(0), address(0), T - 1);
        vm.expectRevert(bytes("slippage")); r.swap{value: 1 ether}(p, 1 ether, type(uint256).max, yo, false, address(0), address(0), T + 60);
        vm.expectRevert(bytes("bad referrer")); r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, yo, address(0), T + 60);
        vm.expectRevert(bytes("bad referrer")); r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, address(0), ref2, T + 60);
        vm.expectRevert(bytes("bad value")); r.swap{value: 1 ether}(p, 2 ether, 1, yo, false, address(0), address(0), T + 60);
        vm.expectRevert(bytes("not a wrapper")); r.swap{value: 1 ether}(p, 1 ether, 1, yo, true, address(0), address(0), T + 60);
        vm.expectRevert(bytes("bad to")); r.swap{value: 1 ether}(p, 1 ether, 1, address(r), false, address(0), address(0), T + 60);
        GiwaRouter.Hop[] memory roto = _dos(_h(address(pWM), 2, address(weth), address(meme)), _h(address(pUW), 2, address(usd), address(weth)));
        vm.expectRevert(bytes("broken path")); r.swap{value: 1 ether}(roto, 1 ether, 1, yo, false, address(0), address(0), T + 60);
        vm.stopPrank();
    }

    function test_callback_solo_del_pool_en_curso() public {
        vm.expectRevert(bytes("bad callback")); r.uniswapV3SwapCallback(1 ether, -1, "");
    }

    function test_eth_directo_rechazado() public {
        vm.prank(yo); (bool ok, ) = address(r).call{value: 1 ether}(""); assertFalse(ok);
    }

    // ---------------------------------------------------------------- leftovers and sweep
    function test_saldo_previo_no_se_lo_lleva_el_siguiente_solo_sweep() public {
        meme.mint(address(r), 500e18);                                          // sent to the router by mistake
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(meme), address(weth)));
        uint256 m0 = meme.balanceOf(yo);
        vm.prank(yo); r.swap(p, 1000e18, 1, yo, true, address(0), address(0), T + 60);
        assertEq(meme.balanceOf(yo), m0 - 1000e18, "the stray balance is not refunded to the trader");
        assertEq(meme.balanceOf(address(r)), 500e18);
        vm.prank(address(0xD00D)); r.sweep(address(meme));                      // anyone can call it; it goes to the treasury
        assertEq(meme.balanceOf(tes), 500e18); assertEq(meme.balanceOf(address(r)), 0);
    }

    function test_sin_fee_cuando_la_comision_es_cero() public {
        ks.setFees(0, 0);
        GiwaRouter.Hop[] memory p = _uno(_h(address(pWM), 2, address(weth), address(meme)));
        vm.prank(yo); r.swap{value: 1 ether}(p, 1 ether, 1, yo, false, ref1, address(0), T + 60);
        assertEq(tes.balance, 0); assertEq(vault.balanceOf(ref1), 0);
    }
}
