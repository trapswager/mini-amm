// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../../src/MiniAMM.sol";

/// @notice Plain mintable ERC-20 for tests.
contract MockERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice ERC-777-like token: whenever the pool sends it out, it calls back into the pool
///         and tries to swap again at the (possibly stale) price. Records what happened.
contract CallbackToken is ERC20 {
    MiniAMM public pool;
    IERC20 public otherToken;
    bool public attackEnabled;
    bool public attackAttempted;
    bool public attackSucceeded;
    bytes public attackRevertData;

    constructor() ERC20("Callback", "CB") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setAttack(MiniAMM pool_, IERC20 otherToken_, bool enabled) external {
        pool = pool_;
        otherToken = otherToken_;
        attackEnabled = enabled;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (attackEnabled && from == address(pool) && !attackAttempted) {
            attackAttempted = true;
            // re-enter: buy this token again with the other token
            try pool.swap(otherToken, 1_000, 0, to) returns (uint256) {
                attackSucceeded = true;
            } catch (bytes memory reason) {
                attackRevertData = reason;
            }
        }
    }
}
