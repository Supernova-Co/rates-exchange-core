// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { AccumulatorLib } from "src/oracle/AccumulatorLib.sol";
import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {
  MessageHashUtils
} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { Errors } from "src/libraries/Errors.sol";

contract Accumulator is AccessControl {
  using AccumulatorLib for AccumulatorLib.State;

  bytes32 public constant RELAYER_ROLE = keccak256("RELAYER_ROLE");

  bytes32 public constant FORWARD_RATE_ROLE = keccak256("FORWARD_RATE_ROLE");

  bytes32 public constant ATTESTER_ROLE = keccak256("ATTESTER_ROLE");

  bytes32 public constant INDEX_ATTESTATION_TYPEHASH =
    keccak256(
      "IndexAttestation(address underlyingKey,uint256 timestamp,uint256 indexRay)"
    );

  bytes32 public constant EIP712_DOMAIN_TYPEHASH =
    keccak256(
      "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );

  bytes32 public constant NAME_HASH = keccak256("superRateSwapAccumulator");

  bytes32 public constant VERSION_HASH = keccak256("1");

  mapping(address => AccumulatorLib.State) public underlyingKeyToState;

  bool public isInitialized = true;

  mapping(address => bool) public attestationRequired;

  uint256 public attesterThreshold;

  function initialize(address _guardian, address _relayer) external {
    if (isInitialized) revert Errors.AlreadyInitialized();
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    _grantRole(RELAYER_ROLE, _relayer);
    isInitialized = true;
  }

  function pushRateInfo(
    address underlyingKey,
    uint256 timestamp,
    uint256 newRayIndex
  ) external onlyRole(RELAYER_ROLE) {
    if (attestationRequired[underlyingKey]) revert Errors.AttestationRequired();
    _push(underlyingKey, timestamp, newRayIndex);
  }

  function pushAttestedRateInfo(
    address underlyingKey,
    uint256 timestamp,
    uint256 newRayIndex,
    bytes[] calldata signatures
  ) external onlyRole(RELAYER_ROLE) {
    if (timestamp == 0) revert Errors.ZeroTimestamp();
    _verifyAttestation(underlyingKey, timestamp, newRayIndex, signatures);
    _push(underlyingKey, timestamp, newRayIndex);
  }

  function _verifyAttestation(
    address underlyingKey,
    uint256 timestamp,
    uint256 newRayIndex,
    bytes[] calldata signatures
  ) internal view {
    uint256 threshold = attesterThreshold == 0 ? 1 : attesterThreshold;
    if (signatures.length < threshold) revert Errors.InsufficientAttestations();
    bytes32 digest = MessageHashUtils.toTypedDataHash(
      DOMAIN_SEPARATOR(),
      keccak256(
        abi.encode(INDEX_ATTESTATION_TYPEHASH, underlyingKey, timestamp, newRayIndex)
      )
    );
    address prev;
    for (uint256 i; i < signatures.length; ++i) {
      address signer = ECDSA.recover(digest, signatures[i]);
      if (signer <= prev) revert Errors.UnsortedAttesters();
      if (!hasRole(ATTESTER_ROLE, signer)) revert Errors.InvalidAttester();
      prev = signer;
    }
  }

  function _push(address underlyingKey, uint256 timestamp, uint256 newRayIndex) internal {
    if (timestamp == 0) timestamp = block.timestamp;
    if (timestamp > block.timestamp) revert Errors.FutureTimestamp();
    if (newRayIndex == 0) revert Errors.InvalidParam();
    uint epoch;
    bool written = true;
    AccumulatorLib.State storage state = underlyingKeyToState[underlyingKey];
    if (state.epochLength == 0) {
      state.init(12 seconds, timestamp, newRayIndex);
    } else {
      (epoch, written) = state.push({ ts: timestamp, newIndexRay: newRayIndex });
    }
    if (written)
      emit MarketDataPushed(underlyingKey, state.model, epoch, timestamp, newRayIndex);
  }

  function getEpochForMarket(
    address underlyingKey,
    uint256 epoch
  ) external view returns (AccumulatorLib.CheckPoint memory point) {
    point = underlyingKeyToState[underlyingKey].points[epoch];
  }

  function getEpochForTimestamp(
    address underlyingKey,
    uint256 timestamp
  ) external view returns (uint256 epochNumber) {
    epochNumber = underlyingKeyToState[underlyingKey].getEpochForTs(timestamp);
  }

  function isEpochAligned(
    address underlyingKey,
    uint256 timestamp
  ) external view returns (bool aligned) {
    aligned = underlyingKeyToState[underlyingKey].isEpochAligned(timestamp);
  }

  function getGrowthFloat(
    address underlyingKey,
    uint256 timestampStart,
    uint256 timestampEnd
  ) external view returns (uint256 growthFloat) {
    growthFloat = underlyingKeyToState[underlyingKey].growthFloatBetween(
      timestampStart,
      timestampEnd
    );
  }

  function getIndexAtTimestampForMarket(
    address underlyingKey,
    uint256 timestamp
  ) external view returns (uint256 index) {
    index = underlyingKeyToState[underlyingKey].indexAtTimestamp(timestamp);
  }

  function setForwardRateStaleness(
    address underlyingKey,
    uint256 newMaxStaleness
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit MaxForwardRateStalenessChanged(
      underlyingKeyToState[underlyingKey].maxForwardRateStaleness,
      newMaxStaleness
    );
    underlyingKeyToState[underlyingKey].maxForwardRateStaleness = newMaxStaleness;
  }

  function setMaxAprRay(
    address underlyingKey,
    uint256 newMaxAprRay
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit MaxAprRayChanged(
      underlyingKey,
      underlyingKeyToState[underlyingKey].maxAprRay,
      newMaxAprRay
    );
    underlyingKeyToState[underlyingKey].maxAprRay = newMaxAprRay;
  }

  function setAttestationRequired(
    address underlyingKey,
    bool required
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    attestationRequired[underlyingKey] = required;
    emit AttestationRequiredSet(underlyingKey, required);
  }

  function setAttesterThreshold(
    uint256 newThreshold
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit AttesterThresholdChanged(attesterThreshold, newThreshold);
    attesterThreshold = newThreshold;
  }

  function setForwardRateWad(
    address underlyingKey,
    uint256 rateWad
  ) external onlyRole(FORWARD_RATE_ROLE) {
    if (rateWad == 0 || rateWad > AccumulatorLib.MAX_FORWARD_RATE_WAD)
      revert Errors.InvalidForwardRate();
    underlyingKeyToState[underlyingKey].forwardRateWad = rateWad;
    underlyingKeyToState[underlyingKey].lastForwardRatePush = block.timestamp;
    emit ForwardRatePushed(underlyingKey, rateWad);
  }

  function getForwardLookingRateForMarket(
    address underlyingKey
  ) external view returns (uint256 rateWad) {
    AccumulatorLib.State storage state = underlyingKeyToState[underlyingKey];
    uint256 window = state.maxForwardRateStaleness;
    if (
      window == 0 ||
      state.lastForwardRatePush == 0 ||
      block.timestamp - state.lastForwardRatePush > window
    ) revert Errors.StaleForwardRate();
    return state.forwardRateWad;
  }

  function maxAprRay(address underlyingKey) external view returns (uint256 cap) {
    cap = underlyingKeyToState[underlyingKey].maxAprRay;
  }

  function DOMAIN_SEPARATOR() public view returns (bytes32) {
    return
      keccak256(
        abi.encode(
          EIP712_DOMAIN_TYPEHASH,
          NAME_HASH,
          VERSION_HASH,
          block.chainid,
          address(this)
        )
      );
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  event MarketDataPushed(
    address mktUnderlying,
    AccumulatorLib.OracleType model,
    uint256 epoch,
    uint256 timestamp,
    uint256 rayIndex
  );

  event MaxForwardRateStalenessChanged(
    uint256 oldStalenessThreshold,
    uint256 newStalenessThreshold
  );

  event ForwardRatePushed(address mktUnderlying, uint256 rateWad);

  event AttestationRequiredSet(address mktUnderlying, bool required);

  event AttesterThresholdChanged(uint256 oldThreshold, uint256 newThreshold);

  event MaxAprRayChanged(
    address mktUnderlying,
    uint256 oldMaxAprRay,
    uint256 newMaxAprRay
  );
}
