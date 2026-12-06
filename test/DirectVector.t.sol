// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import "forge-std/Test.sol";
import "../src/GiwaDelegate.sol";
import "../src/GiwaKeepers.sol";
import "../src/GiwaRefVault.sol";
/// fixed vector: the off-chain code (ethers TypedDataEncoder, DIRECT_TYPES in signed-orders.js / wallet.js) must give these
/// same digests (test/direct-order.test.js). forge test --match-contract DirectVectorTest -vv prints them.
contract DirectVectorTest is Test {
    function test_vector() public {
        vm.chainId(91342);
        GiwaRefVault v = new GiwaRefVault(address(0xD0E0), address(0), 0.001 ether);
        address[] memory k = new address[](1); k[0] = address(0xC0FFEE);
        GiwaKeepers ks = new GiwaKeepers(address(this), address(0x6A2D), k, address(0x7E50));
        GiwaDelegate del = new GiwaDelegate(address(v), address(ks));
        uint256 pk = 0xA11CE; address w = vm.addr(pk);
        vm.signAndAttachDelegation(address(del), pk);
        GiwaDelegate.Order memory o = GiwaDelegate.Order({token: address(0x1111111111111111111111111111111111111111), buy: false, amount: 12345, bps: 10000,
            minPrice: 98e16, maxGas: 1e15, kind: 2, trigger: 2e15, deadline: 2000000000, nonce: 42, ref1: address(0x2222222222222222222222222222222222222222), ref2: address(0)});
        GiwaDelegate.SignedCall[] memory c = new GiwaDelegate.SignedCall[](2);
        c[0] = GiwaDelegate.SignedCall(address(0x1111111111111111111111111111111111111111), 0,
            abi.encodeWithSelector(0x095ea7b3, address(0x3333333333333333333333333333333333333333), uint256(0)), 37);
        c[1] = GiwaDelegate.SignedCall(address(0x3333333333333333333333333333333333333333), 0, abi.encodeWithSelector(0xdeadbeef, uint256(0), uint256(1)), 5);
        bytes32 d = GiwaDelegate(payable(w)).hashDirectOrder(o, false, c);
        bytes32 dr = GiwaDelegate(payable(w)).hashDirectOrder(o, true, c);
        bytes32 po = GiwaDelegate(payable(w)).hashOrder(o);
        console.log("wallet", w);
        console.logBytes32(d); console.logBytes32(dr); console.logBytes32(po);
        assertEq(po, 0x640ec4c2d0ca83e38c4356bb3509d2cf3966198931cb0145a59e309c1165d454, "the plain Order digest is unchanged");
    }
}
