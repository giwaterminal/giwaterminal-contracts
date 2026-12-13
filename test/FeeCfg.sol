// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "../src/GiwaKeepers.sol";

/// fee settings for tests that only need a treasury (owner 0xBEEF, no keepers, 1 % / 0.9 %)
function feeCfg(address treasury) returns (address) {
    return address(new GiwaKeepers(address(0xBEEF), address(0), new address[](0), treasury));
}
