// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Plain fixed-supply ERC-20 used for every coin launched from ORELYX.
/// No owner, no mint, no fees, no blacklist. The whole supply goes to the deployer,
/// who places it into a locked Uniswap v4 pool in the same launch flow.
contract OrelyxToken is ERC20 {
    address private constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    constructor(string memory name_, string memory symbol_, uint256 supply_) ERC20(name_, symbol_) {
        _mint(msg.sender, supply_);
        // Lets the deployer add liquidity through Uniswap's Permit2 without an extra approve transaction.
        _approve(msg.sender, PERMIT2, type(uint256).max);
    }
}
