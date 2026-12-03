// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @dev ERC-8056 stand-in (the corporate-action multiplier calendar):
///      the executor's dividend-window probe reads effectiveAt /
///      newUIMultiplier / uiMultiplier off the ASSET token. Default
///      state = "nothing scheduled" (effectiveAt 0, no change).
contract MockERC8056Token {
    uint256 public uiMultiplier = 1e18;
    uint256 public newUIMultiplier = 1e18;
    uint256 public effectiveAt;

    /// Schedule a pending corporate action (a dividend reinvestment
    /// or a split) effective at `at_`.
    function schedule(uint256 next_, uint256 at_) external {
        newUIMultiplier = next_;
        effectiveAt = at_;
    }
}
