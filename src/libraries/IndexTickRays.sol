// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;
import { Errors } from "src/libraries/Errors.sol";

library IndexTicksRay {
  function tickToIndex(
    uint256 tick,
    uint256 minIndexRay,
    uint256 tickSpacingRay
  ) internal pure returns (uint256) {
    return minIndexRay + tick * tickSpacingRay;
  }

  function indexToTick(
    uint256 indexRay,
    uint256 minRateRay,
    uint256 tickSpacingRay
  ) internal pure returns (uint256) {
    if (indexRay < minRateRay) revert Errors.RateLtMin();
    return (indexRay - minRateRay) / tickSpacingRay;
  }

  function snapToTick(
    uint256 indexRay,
    uint256 minIndexRay,
    uint256 tickSpacingRay,
    bool roundUp
  ) internal pure returns (uint256) {
    if (tickSpacingRay == 0) revert Errors.InvalidSpacing();
    if (indexRay < minIndexRay) revert Errors.RateLtMin();
    uint256 tick = (indexRay - minIndexRay + (roundUp ? tickSpacingRay - 1 : 0)) /
      tickSpacingRay;
    return minIndexRay + tick * tickSpacingRay;
  }
}
