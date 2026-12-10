// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;
import { Errors } from "src/libraries/Errors.sol";

library AccumulatorLib {
  using AccumulatorLib for State;

  uint256 constant RAY = 1e27;
  uint256 constant SECONDS_PER_YEAR = 365 days;

  enum OracleType {
    Trusted,
    ThirdPartyAttested
  }

  struct State {
    OracleType model;
    uint256 startEpochTs;
    uint256 epochLength;
    mapping(uint256 => CheckPoint) points;
    uint256 lastIndexRay;
    uint256 forwardRateWad;
    uint256 lastForwardRatePush;
    uint256 maxForwardRateStaleness;
    uint256 lastPushTs;
    uint256 maxAprRay;
  }

  struct CheckPoint {
    uint256 timestamp;
    uint256 indexRay;
  }

  uint256 internal constant DEFAULT_MAX_APR_RAY = 20e27;

  uint256 internal constant MAX_FORWARD_RATE_WAD = 10e18;

  function init(
    State storage s,
    uint256 epochLength,
    uint256 initialTimestamp,
    uint256 initialIndex
  ) internal {
    CheckPoint memory p = CheckPoint({
      timestamp: initialTimestamp,
      indexRay: initialIndex
    });
    s.startEpochTs = initialTimestamp;
    s.points[0] = p;
    s.epochLength = epochLength;
    s.lastIndexRay = initialIndex;
    s.lastPushTs = initialTimestamp;
    if (s.maxAprRay == 0) s.maxAprRay = DEFAULT_MAX_APR_RAY;
  }

  function checkPushBounds(State storage s, uint ts, uint newIndexRay) internal view {
    if (s.lastIndexRay == 0) return;
    if (newIndexRay < s.lastIndexRay && ts >= s.lastPushTs)
      revert Errors.NonMonotonicIndex();
    if (ts >= s.lastPushTs) {
      uint256 maxDelta = (s.lastIndexRay * s.maxAprRay * (ts - s.lastPushTs)) /
        (RAY * SECONDS_PER_YEAR);
      if (newIndexRay - s.lastIndexRay > maxDelta) revert Errors.ExcessiveIndexGrowth();
    } else {
      if (newIndexRay > s.lastIndexRay) revert Errors.NonMonotonicIndex();
    }
  }

  function push(
    State storage s,
    uint ts,
    uint newIndexRay
  ) internal returns (uint256 epoch, bool written) {
    epoch = (ts - s.startEpochTs) / s.epochLength;
    if (s.points[epoch].timestamp != 0) return (epoch, false);
    if (s.maxAprRay != 0) s.checkPushBounds(ts, newIndexRay);
    if (ts >= s.lastPushTs) {
      s.lastIndexRay = newIndexRay;
      s.lastPushTs = ts;
    }
    s.points[epoch] = CheckPoint({ timestamp: ts, indexRay: newIndexRay });
    written = true;
  }

  function getEpochForTs(State storage s, uint ts) internal view returns (uint256 epoch) {
    epoch = (ts - s.startEpochTs) / s.epochLength;
  }

  function indexAtTimestamp(
    State storage s,
    uint256 ts
  ) internal view returns (uint256 indexAtTs) {
    uint epoch = s.getEpochForTs(ts);
    CheckPoint memory p = s.points[epoch];
    if (p.timestamp == 0) revert Errors.NoData();
    return p.indexRay;
  }

  function growthFloatBetween(
    State storage s,
    uint t0,
    uint t1
  ) internal view returns (uint256 growthFloat) {
    if (t0 > t1) revert Errors.NegRange();
    if (t0 == t1) return RAY;
    uint indexStart = s.indexAtTimestamp(t0);
    uint indexEnd = s.indexAtTimestamp(t1);
    return (indexEnd - indexStart) + RAY;
  }

  function isEpochAligned(State storage s, uint ts) internal view returns (bool) {
    if (s.epochLength == 0 || ts < s.startEpochTs) return false;
    return (ts - s.startEpochTs) % s.epochLength == 0;
  }
}
