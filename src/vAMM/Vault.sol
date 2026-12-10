// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { ClearingHouse } from "src/ClearingHouse.sol";
import { Manager } from "src/Manager.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { Errors } from "src/libraries/Errors.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

contract Vault is AccessControl {
  using SafeCast for uint256;
  bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

  bytes32 public constant MANAGER_ROLE = keccak256("MANAGER_ROLE");

  bytes32 public constant ROUTER_ROLE = keccak256("ROUTER_ROLE");

  bytes32 public constant GLOBAL_FEE_ROLE = keccak256("GLOBAL_FEE_ROLE");

  uint256 public constant SCALE_FLOOR_WAD = 1e12;

  uint256 public constant MIN_SHARES = 1e15;

  uint256 public constant MIN_DEPOSIT_PPS = 1e16;

  bool public wasInitialized = true;

  mapping(bytes32 mktId => mapping(address user => uint256 shares)) public balance;

  uint256 public defaultFundingFeeBps;

  uint256 public exposureCapDivisor;

  Manager public manager;

  ClearingHouse public clearingHouse;

  SuperRateSwapVAMMSingleton public vamm;

  mapping(bytes32 => MarketVaultState) internal _marketVaultState;

  mapping(bytes32 => bool) public isSubscriptionClosed;

  uint256 public defaultVaultCap;

  uint256 public defaultOpenInterestCap;

  uint256 public earlyVaultWithdrawalFee;

  uint256 public defaultVaultLtvE5;

  uint256 public defaultOiCapGrowthCeilingWad;

  mapping(bytes32 mktId => mapping(uint256 epoch => uint256 accWad))
    public longEpochTerminalAccWad;

  mapping(bytes32 mktId => mapping(uint256 epoch => uint256 scaleWad))
    public longEpochTerminalScaleWad;

  uint256 public constant WRITE_OFF_DUST_WAD = 1e15;

  uint256 public constant MIN_TOUCH_WRITE_OFF_HEALTH_E5 = 0.95e5;

  mapping(bytes32 => uint256) public touchWriteOffHealthE5;

  uint256 public defaultTouchWriteOffHealthE5;

  mapping(bytes32 mktId => bool) public isBornMatched;

  struct Settlement {
    uint256 payment;
    int256 quote;
    uint256 accWad;
    uint256 scaleWad;
    uint256 epoch;
  }

  struct SidePool {
    uint256 accPerNotionalWad;
    uint256 totalNotionalWad;
  }

  struct MarketVaultState {
    uint256 startTs;
    uint256 maturityTs;
    int256 accruedFunding;
    int256 vaultPnL;
    uint256 lastAccrued;
    SidePool longPool;
    SidePool shortPool;
    uint256 fundingFeeBps;
    uint256 totalAssets;
    uint256 totalShares;
    uint256 vaultCap;
    uint256 openInterestCap;
    uint256 vaultLtvE5;
    bool matchedMode;
    uint256 longScaleWad;
    uint256 oiCapGrowthCeilingWad;
    uint256 longEpoch;
    uint256 longAccCarryWad;
  }

  struct FundingSnap {
    uint256 maturityTs;
    uint256 startTs;
    uint256 lastAcc;
    uint256 longN;
    uint256 shortN;
  }

  function initialize(
    address _guardian,
    address _operator,
    address _clearingHouse,
    address _manager,
    address _vamm,
    uint256 _defaultFundingFeeBps,
    uint256 _defaultVaultCap
  ) external {
    if (wasInitialized) revert Errors.AlreadyInitialized();
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    _grantRole(OPERATOR_ROLE, _operator);
    manager = Manager(_manager);
    clearingHouse = ClearingHouse(_clearingHouse);
    vamm = SuperRateSwapVAMMSingleton(_vamm);
    defaultFundingFeeBps = _defaultFundingFeeBps;
    wasInitialized = true;
    exposureCapDivisor = 4;
    defaultVaultLtvE5 = 0.2e5;
    defaultVaultCap = _defaultVaultCap;
    defaultOpenInterestCap = 50_000_000e18;
    defaultOiCapGrowthCeilingWad = 10e18;
  }

  function initializeMarket(
    bytes32 mktId,
    uint256 startTs,
    uint256 maturityTs
  ) external onlyRole(MANAGER_ROLE) {
    if ((maturityTs - startTs) % 12 != 0) revert Errors.MaturityNotEpochAligned();
    MarketVaultState storage s = _marketVaultState[mktId];
    s.startTs = startTs;
    s.lastAccrued = startTs;
    s.maturityTs = maturityTs;
    s.fundingFeeBps = defaultFundingFeeBps;
    s.vaultCap = defaultVaultCap;
    s.openInterestCap = defaultOpenInterestCap;
    s.vaultLtvE5 = defaultVaultLtvE5;
    s.oiCapGrowthCeilingWad = defaultOiCapGrowthCeilingWad;
    touchWriteOffHealthE5[mktId] = defaultTouchWriteOffHealthE5;
  }

  function initializeBornMatched(bytes32 mktId) external {
    if (msg.sender != address(vamm)) revert Errors.OnlyVamm();
    isBornMatched[mktId] = true;
    _marketVaultState[mktId].matchedMode = true;
    emit MatchedModeEntered(mktId, 1e18);
  }

  function settleFunding(
    bytes32 mktId,
    uint256 growthRay
  ) external onlyRole(MANAGER_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    FundingSnap memory f;
    f.maturityTs = s.maturityTs;
    f.lastAcc = s.lastAccrued;
    if (f.maturityTs == f.lastAcc) return;

    uint qNow;
    {
      uint clampedTs = block.timestamp;
      if (clampedTs > f.maturityTs) clampedTs = f.maturityTs;
      f.startTs = s.startTs;
      uint256 elapsed = clampedTs - f.startTs;
      elapsed = (elapsed / 12) * 12;
      qNow = f.startTs + elapsed;
      if (qNow == f.lastAcc) return;
    }
    f.longN = s.longPool.totalNotionalWad;
    f.shortN = s.shortPool.totalNotionalWad;
    uint256 rateWad;
    uint256 feeRateWad;
    {
      uint256 deltaRay = growthRay - 1e27;
      rateWad = _scaleRayToNotional(deltaRay);
      feeRateWad = (((s.fundingFeeBps * 1e18) / 10_000) * (qNow - f.lastAcc)) / 365 days;
    }
    uint256 totalShortPayment = (f.shortN * (rateWad + feeRateWad)) / 1e18;
    uint256 totalLongPayment = (f.longN *
      (rateWad > feeRateWad ? rateWad - feeRateWad : 0)) / 1e18;

    uint totalFees;
    {
      uint256 longFeeBase = rateWad > feeRateWad
        ? (f.longN * feeRateWad) / 1e18
        : (f.longN * rateWad) / 1e18;
      totalFees = (f.shortN * feeRateWad) / 1e18 + longFeeBase;
    }

    if (
      (totalLongPayment + totalShortPayment == 0) &&
      totalFees == 0 &&
      f.maturityTs > block.timestamp &&
      (f.longN + f.shortN == 0 ||
        s.matchedMode ||
        s.vaultPnL >= 0 ||
        _vaultHeadroom(mktId) != 0)
    ) {
      s.lastAccrued = qNow;
      return;
    }

    int256 vaultFlow = totalShortPayment.toInt256() - totalLongPayment.toInt256();

    {
      uint256 lpFees = _accrueProtocolSettlementFee(mktId, totalFees, vaultFlow);
      s.accruedFunding += lpFees.toInt256();
    }

    uint phi = 1e18;
    if (vaultFlow != 0) {
      int256 headroom = _vaultHeadroom(mktId);
      if (headroom + vaultFlow < int(0)) phi = _abs((headroom * 1e18) / vaultFlow);
    }

    uint256 shortRate = rateWad + feeRateWad;
    uint256 longRate = rateWad > feeRateWad ? rateWad - feeRateWad : 0;

    if (totalShortPayment < totalLongPayment) {
      uint256 deltaLong = phi == 1e18
        ? longRate
        : (totalShortPayment * 1e18 + phi * _abs(vaultFlow)) / f.longN;

      uint realizedLong = _accrueLongPool(s, deltaLong);

      uint realizedShort = f.shortN > 0 ? _accruePool(s.shortPool, shortRate) : 0;

      s.vaultPnL += realizedShort.toInt256() - realizedLong.toInt256();
    } else if (totalShortPayment >= totalLongPayment) {
      uint realizedShort = f.shortN > 0 ? _accruePool(s.shortPool, shortRate) : 0;

      uint realizedLong = f.longN > 0 ? _accrueLongPool(s, longRate) : 0;

      s.vaultPnL += realizedShort.toInt256() - realizedLong.toInt256();
    }

    if (
      !s.matchedMode && (phi < 1e18 || (s.vaultPnL < 0 && _vaultHeadroom(mktId) == 0))
    ) {
      s.matchedMode = true;
      emit MatchedModeEntered(mktId, phi);
      if (f.maturityTs > block.timestamp) _executeWindDown(mktId, s);
    }

    if (f.maturityTs <= block.timestamp && s.vaultPnL != 0) {
      emit MarketSettledAtMaturity(mktId, s.vaultPnL, s.accruedFunding);
      s.totalAssets = s.vaultPnL < 0
        ? saturatingSub(s.totalAssets, _abs(s.vaultPnL))
        : s.totalAssets + uint(s.vaultPnL);
      s.vaultPnL = 0;
      s.lastAccrued = f.maturityTs;
    } else {
      s.lastAccrued = qNow;
    }

    emit FundingSettled(
      mktId,
      s.longPool.accPerNotionalWad,
      s.shortPool.accPerNotionalWad,
      totalFees,
      phi
    );
  }

  function modifyTotalTally(
    bytes32 mktId,
    bool bypassCheck,
    int256 deltaLong,
    int256 deltaShort
  ) external onlyRole(MANAGER_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    int256 preNet = s.shortPool.totalNotionalWad.toInt256() -
      s.longPool.totalNotionalWad.toInt256();
    if (deltaLong < 0) s.longPool.totalNotionalWad -= _abs(deltaLong);
    if (deltaLong > 0) s.longPool.totalNotionalWad += _abs(deltaLong);
    if (deltaShort < 0) s.shortPool.totalNotionalWad -= _abs(deltaShort);
    if (deltaShort > 0) s.shortPool.totalNotionalWad += _abs(deltaShort);

    int256 postNet = s.shortPool.totalNotionalWad.toInt256() -
      s.longPool.totalNotionalWad.toInt256();
    if (!bypassCheck) _checkVaultGuardRails(mktId, preNet, postNet);
  }

  function accrueBase(
    bytes32 mktId,
    int256 baseToAccrue
  ) external onlyRole(MANAGER_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (baseToAccrue < 0 && s.totalAssets.toInt256() + s.vaultPnL + baseToAccrue < 0)
      revert Errors.VaultPayoutExceedsHeadroom();
    s.accruedFunding += baseToAccrue;
    s.vaultPnL += baseToAccrue;
    emit BaseAccrued(mktId, baseToAccrue);
  }

  function _vaultHeadroom(
    bytes32 mktId
  ) internal view returns (int256 availableAllocation) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (s.totalAssets.toInt256() + s.vaultPnL < 0) return 0;
    return s.totalAssets.toInt256() + s.vaultPnL;
  }

  function vaultNAV(bytes32 mktId) public view returns (int256 availableAllocation) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (s.totalAssets.toInt256() + s.vaultPnL < 0) return 0;

    int exposureQuote = s.shortPool.totalNotionalWad.toInt256() -
      s.longPool.totalNotionalWad.toInt256();
    int interimPnL = s.vaultPnL;
    if (s.matchedMode || block.timestamp >= s.maturityTs)
      return s.totalAssets.toInt256() + interimPnL;

    if (exposureQuote == 0) {} else if (exposureQuote > 0) {
      uint toCover = vamm.solveForBaseNeededForQuote(mktId, uint(exposureQuote), true);
      interimPnL += toCover.toInt256();
    } else {
      uint baseNeededToCloseIncFee = vamm.swapQuoteIn(mktId, uint(-exposureQuote), true);
      interimPnL -= baseNeededToCloseIncFee.toInt256();
    }
    if (s.totalAssets.toInt256() + interimPnL < 0) return 0;
    return s.totalAssets.toInt256() + interimPnL;
  }

  function _checkVaultGuardRails(
    bytes32 mktId,
    int256 preNet,
    int256 postNet
  ) internal view {
    bool crossesZero = postNet != 0 && (preNet ^ postNet) < 0;
    if (_breachedAt(mktId, postNet) && (_abs(postNet) >= _abs(preNet) || crossesZero))
      revert Errors.VaultExceedsRiskParams();
  }

  function _breachedAt(
    bytes32 mktId,
    int256 postNet
  ) internal view returns (bool breached) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (postNet < 0) {
      uint256 spot = vamm.getPrice(mktId);
      uint256 debt = (_abs(postNet) * spot) / 1e18;
      int256 equity = s.totalAssets.toInt256() + s.vaultPnL;
      breached = equity <= 0 || (debt * 1e5) / uint256(equity) > s.vaultLtvE5;
    } else {
      breached = s.vaultPnL < 0 && _abs(s.vaultPnL) > s.totalAssets / exposureCapDivisor;
    }
  }

  function isVammSideBlocked(
    bytes32 mktId,
    bool userIsLong
  ) external view returns (bool) {
    int256 net = netExposureForMarket(mktId);
    if (userIsLong ? net > 0 : net < 0) return false;
    int256 post = userIsLong ? -(_abs(net).toInt256() + 1) : _abs(net).toInt256() + 1;
    return _breachedAt(mktId, post);
  }

  function accrueBadDebt(
    bytes32 mktId,
    address user,
    uint256 badDebt
  ) external onlyRole(MANAGER_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (block.timestamp < s.maturityTs) {
      s.accruedFunding -= badDebt.toInt256();
      s.vaultPnL -= badDebt.toInt256();
    } else {
      uint256 assets = s.totalAssets;
      s.totalAssets = assets > badDebt ? assets - badDebt : 0;
    }
    emit BadDebtWrittenOff(mktId, user, badDebt);
  }

  function headroom(bytes32 mktId) external view returns (uint256 h) {
    h = uint256(_vaultHeadroom(mktId));
    if (netExposureForMarket(mktId) < 0) {
      uint256 nav = uint256(vaultNAV(mktId));
      if (nav < h) h = nav;
    }
  }

  function distributeBaseToLongs(
    bytes32 mktId,
    uint256 amount,
    uint256 quoteAbs
  ) external onlyRole(MANAGER_ROLE) {
    _distributeBaseToLongs(mktId, _marketVaultState[mktId], amount, quoteAbs);
  }

  function _distributeBaseToLongs(
    bytes32 mktId,
    MarketVaultState storage s,
    uint256 amount,
    uint256 quoteAbs
  ) internal {
    if (amount == 0) return;
    uint256 longN = s.longPool.totalNotionalWad;
    uint256 toLongs;
    if (longN > 0) {
      uint256 share = longN < quoteAbs ? (amount * longN) / quoteAbs : amount;
      toLongs = _accrueLongPoolNoCarry(s, (share * 1e18) / longN);
    }
    if (amount > toLongs) {
      int256 toVault = (amount - toLongs).toInt256();
      s.accruedFunding += toVault;
      s.vaultPnL += toVault;
    }
    emit ForfeitedBaseDistributed(mktId, toLongs, amount - toLongs);
  }

  function writeOffTrim(bytes32 mktId, uint256 quote) external onlyRole(MANAGER_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (quote == 0) revert Errors.WriteOffNotEligible();
    uint256 longN = s.longPool.totalNotionalWad;
    uint256 q = quote > longN ? longN : quote;
    if (q > 0) _applyLongTrim(mktId, s, q, longN);
    emit WriteOffTrimmed(mktId, q, s.longScaleWad);
  }

  function depositToVault(
    bytes32 mktId,
    address user,
    uint256 amountAsset
  ) external onlyRole(ROUTER_ROLE) returns (uint256 shares) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (isSubscriptionClosed[mktId]) revert Errors.SubscriptionClosed();
    if (s.maturityTs > block.timestamp) manager.syncFunding(mktId);
    if (block.timestamp >= s.maturityTs) revert Errors.SubscriptionClosed();
    if (s.matchedMode && !isBornMatched[mktId])
      revert Errors.VaultDisabledInMatchedMode();
    uint256 nav = uint(vaultNAV(mktId));
    if (amountAsset + nav > s.vaultCap) revert Errors.VaultCapExceeded();
    (, , , address collateral) = manager.marketToGlobalState(mktId);
    uint256 supply = s.totalShares;
    uint256 principal = amountAsset;
    if (supply != 0) {
      if (nav * 1e18 < MIN_DEPOSIT_PPS * supply) revert Errors.VaultInsolvent();
      int256 net = netExposureForMarket(mktId);
      if (!s.matchedMode && net >= 0 && _breachedAt(mktId, net))
        revert Errors.VaultExceedsRiskParams();
      shares = (amountAsset * supply) / nav;
      if (shares == 0) revert Errors.MinSharesNotMet();
      principal = (shares * s.totalAssets) / supply;
    } else {
      if (s.vaultPnL < 0 && _abs(s.vaultPnL) > s.totalAssets)
        revert Errors.VaultInsolvent();
      if (amountAsset <= MIN_SHARES) revert Errors.MinSharesNotMet();
      (address feeRecipient, ) = manager.settlementFeeConfig();
      balance[mktId][feeRecipient] += MIN_SHARES;
      supply = MIN_SHARES;
      shares = amountAsset - MIN_SHARES;
    }
    clearingHouse.debit(collateral, user, amountAsset);
    balance[mktId][user] += shares;
    s.totalShares = supply + shares;
    s.totalAssets += principal;
    s.vaultPnL += amountAsset.toInt256() - principal.toInt256();
    emit DepositToVaultMarket(mktId, user, amountAsset, shares);
  }

  function withdrawFromVault(
    bytes32 mktId,
    address user,
    uint256 amountShares
  ) external onlyRole(ROUTER_ROLE) returns (uint256 assets) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (isSubscriptionClosed[mktId]) revert Errors.SubscriptionClosed();
    if (s.maturityTs != s.lastAccrued) manager.syncFunding(mktId);
    balance[mktId][user] -= amountShares;
    uint256 supply = s.totalShares;
    uint256 assetsPre = s.totalAssets;
    uint256 nav = uint(vaultNAV(mktId));
    uint256 burned = amountShares;
    if (s.maturityTs > block.timestamp && earlyVaultWithdrawalFee != 0) {
      (address feeRecipient, ) = manager.settlementFeeConfig();
      if (feeRecipient != address(0)) {
        uint256 feeShares = (amountShares * earlyVaultWithdrawalFee + 1e4 - 1) / 1e4;
        balance[mktId][feeRecipient] += feeShares;
        burned -= feeShares;
        emit EarlyWithdrawalFeeCharged(
          mktId,
          user,
          (feeShares * nav) / supply,
          feeShares
        );
      }
    }
    assets = (burned * nav) / supply;
    uint256 principal = (burned * assetsPre) / supply;
    (, , , address collateral) = manager.marketToGlobalState(mktId);
    clearingHouse.credit(collateral, user, assets);
    s.totalAssets = assetsPre - principal;
    s.vaultPnL -= assets.toInt256() - principal.toInt256();
    s.totalShares = supply - burned;
    if (s.maturityTs > block.timestamp && s.totalShares < MIN_SHARES)
      revert Errors.VaultSupplyBelowFloor();
    if (s.maturityTs > block.timestamp && !s.matchedMode) {
      int256 net = netExposureForMarket(mktId);
      _checkVaultGuardRails(mktId, net, net);
    }
    emit WithdrawFromVault(mktId, user, amountShares, assets);
  }

  function donateToVault(bytes32 mktId, uint256 amount) external onlyRole(OPERATOR_ROLE) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (amount == 0) revert Errors.ZeroIn();
    if (s.totalShares == 0) revert Errors.VaultInsolvent();
    (, , , address collateral) = manager.marketToGlobalState(mktId);
    clearingHouse.debit(collateral, msg.sender, amount);
    s.totalAssets += amount;
    if (s.maturityTs != s.lastAccrued) manager.syncFunding(mktId);
    emit DonationToVault(mktId, msg.sender, amount);
  }

  enum VaultParam {
    DefaultVaultCap,
    MarketVaultCap,
    VaultTotalExposureCap,
    DefaultVaultLtvE5,
    MarketVaultLtvE5,
    SubscriptionsClosed,
    DefaultFundingFee,
    FundingFee,
    EarlyWithdrawalFee,
    DefaultTouchWriteOffHealthE5,
    TouchWriteOffHealthE5
  }

  function setParam(VaultParam _param, bytes32 _mktId, uint256 _value) external {
    uint256 old;
    if (_param == VaultParam.DefaultVaultCap) {
      _checkRole(OPERATOR_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      old = defaultVaultCap;
      defaultVaultCap = _value;
    } else if (_param == VaultParam.MarketVaultCap) {
      _checkRole(OPERATOR_ROLE);
      old = _marketVaultState[_mktId].vaultCap;
      _marketVaultState[_mktId].vaultCap = _value;
    } else if (_param == VaultParam.VaultTotalExposureCap) {
      _checkRole(OPERATOR_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value == 0) revert Errors.InvalidExposure();
      old = exposureCapDivisor;
      exposureCapDivisor = _value;
    } else if (_param == VaultParam.DefaultVaultLtvE5) {
      _checkRole(OPERATOR_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value == 0 || _value > 1e5) revert Errors.InvalidExposure();
      old = defaultVaultLtvE5;
      defaultVaultLtvE5 = _value;
    } else if (_param == VaultParam.MarketVaultLtvE5) {
      _checkRole(OPERATOR_ROLE);
      if (_value == 0 || _value > 1e5) revert Errors.InvalidExposure();
      old = _marketVaultState[_mktId].vaultLtvE5;
      _marketVaultState[_mktId].vaultLtvE5 = _value;
    } else if (_param == VaultParam.SubscriptionsClosed) {
      _checkRole(OPERATOR_ROLE);
      old = isSubscriptionClosed[_mktId] ? 1 : 0;
      isSubscriptionClosed[_mktId] = _value != 0;
    } else if (_param == VaultParam.DefaultFundingFee) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 10_000) revert Errors.FeeTooHigh();
      old = defaultFundingFeeBps;
      defaultFundingFeeBps = _value;
    } else if (_param == VaultParam.FundingFee) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_value > 10_000) revert Errors.FeeTooHigh();
      if (block.timestamp >= _marketVaultState[_mktId].maturityTs)
        revert Errors.MarketMatured();
      manager.syncFunding(_mktId);
      old = _marketVaultState[_mktId].fundingFeeBps;
      _marketVaultState[_mktId].fundingFeeBps = _value;
    } else if (_param == VaultParam.EarlyWithdrawalFee) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 1_000) revert Errors.FeeTooHigh();
      old = earlyVaultWithdrawalFee;
      earlyVaultWithdrawalFee = _value;
    } else if (_param == VaultParam.DefaultTouchWriteOffHealthE5) {
      _checkRole(OPERATOR_ROLE);
      if (_mktId != bytes32(0) || !_validTouchHealth(_value))
        revert Errors.InvalidParam();
      old = defaultTouchWriteOffHealthE5;
      defaultTouchWriteOffHealthE5 = _value;
    } else if (_param == VaultParam.TouchWriteOffHealthE5) {
      _checkRole(OPERATOR_ROLE);
      if (!_validTouchHealth(_value)) revert Errors.InvalidParam();
      old = touchWriteOffHealthE5[_mktId];
      touchWriteOffHealthE5[_mktId] = _value;
    } else {
      revert Errors.InvalidParam();
    }
    emit ParamSet(_param, _mktId, old, _value);
  }

  function setDefaultOpenInterestCap(
    uint256 _newOpenInterestCap,
    uint256 _newGrowthCeilingWad
  ) external onlyRole(OPERATOR_ROLE) {
    if (_newGrowthCeilingWad != 0 && _newGrowthCeilingWad < 1e18) {
      revert Errors.InvalidOiCapGrowthCeiling();
    }
    emit DefaultOpenInterestCapSet(
      defaultOpenInterestCap,
      _newOpenInterestCap,
      _newGrowthCeilingWad
    );
    defaultOpenInterestCap = _newOpenInterestCap;
    defaultOiCapGrowthCeilingWad = _newGrowthCeilingWad;
  }

  function setMarketOpenInterestCap(
    bytes32 mktId,
    uint256 newCap,
    uint256 newGrowthCeilingWad
  ) external onlyRole(OPERATOR_ROLE) {
    if (newGrowthCeilingWad != 0 && newGrowthCeilingWad < 1e18) {
      revert Errors.InvalidOiCapGrowthCeiling();
    }
    emit OpenInterestCapSet(mktId, newCap, newGrowthCeilingWad);
    MarketVaultState storage s = _marketVaultState[mktId];
    s.openInterestCap = newCap;
    s.oiCapGrowthCeilingWad = newGrowthCeilingWad;
  }

  function openInterestState(
    bytes32 mktId
  )
    external
    view
    returns (uint256 longNotionalWad, uint256 shortNotionalWad, uint256 capWad)
  {
    MarketVaultState storage s = _marketVaultState[mktId];
    return (
      s.longPool.totalNotionalWad,
      s.shortPool.totalNotionalWad,
      _effectiveOpenInterestCap(mktId, s)
    );
  }

  function effectiveOpenInterestCap(bytes32 mktId) external view returns (uint256) {
    return _effectiveOpenInterestCap(mktId, _marketVaultState[mktId]);
  }

  function _effectiveOpenInterestCap(
    bytes32 mktId,
    MarketVaultState storage s
  ) internal view returns (uint256) {
    if (s.matchedMode && !isBornMatched[mktId]) return 0;
    uint256 cap = s.openInterestCap;
    if (cap == 0 || cap == type(uint256).max) return type(uint256).max;
    uint256 ceilingWad = s.oiCapGrowthCeilingWad;
    if (ceilingWad == 0) return cap;
    uint256 window = s.maturityTs - s.startTs;
    uint256 elapsed = block.timestamp <= s.startTs ? 0 : block.timestamp - s.startTs;
    elapsed = (elapsed / 12) * 12;
    uint256 factorWad;
    if (elapsed >= window) {
      factorWad = ceilingWad;
    } else {
      factorWad = RateSwapVammLib.sqrt((window * 1e36) / (window - elapsed));
      if (factorWad > ceilingWad) factorWad = ceilingWad;
    }
    if (cap > type(uint256).max / factorWad) return type(uint256).max;
    return (cap * factorWad) / 1e18;
  }

  function lastAccrued(
    bytes32 mktId
  ) external view returns (uint256 lastAccruedTimestamp) {
    return _marketVaultState[mktId].lastAccrued;
  }

  function balanceOf(
    bytes32 mktId,
    address user
  ) external view returns (uint256 balanceShares) {
    return balance[mktId][user];
  }

  function totalSupply(bytes32 mktId) external view returns (uint256 total) {
    return _marketVaultState[mktId].totalShares;
  }

  function pricePerShare(bytes32 mktId) external view returns (uint256 pps) {
    MarketVaultState storage s = _marketVaultState[mktId];
    if (s.totalShares == 0) return 1e18;
    return (uint(vaultNAV(mktId)) * 1e18) / s.totalShares;
  }

  function marketVaultState(
    bytes32 mktId
  ) external view returns (MarketVaultState memory s) {
    return _marketVaultState[mktId];
  }

  function isMatchedMarket(bytes32 mktId) external view returns (bool) {
    return _marketVaultState[mktId].matchedMode;
  }

  function _validTouchHealth(uint256 v) internal pure returns (bool) {
    return v == 0 || (v >= MIN_TOUCH_WRITE_OFF_HEALTH_E5 && v <= 1e6);
  }

  function touchWriteOffCheck(
    bytes32 mktId,
    address user,
    uint256 debt,
    uint256 base
  ) external onlyRole(MANAGER_ROLE) returns (uint256 debtAtMark) {
    MarketVaultState storage m = _marketVaultState[mktId];
    if (m.matchedMode) return base <= WRITE_OFF_DUST_WAD ? type(uint256).max : 0;
    uint256 h = touchWriteOffHealthE5[mktId];
    if (h == 0 || block.timestamp >= m.maturityTs) return 0;
    SuperRateSwapVAMMSingleton v = manager.vamm();
    uint256 twap = v.getTimeWeightedPricePerMarketCurrent(mktId);
    debtAtMark = (debt * twap) / 1e18;
    if (base != 0) {
      uint256 health = (debtAtMark * 1e5) / base;
      if (health <= manager.mktIdToLtv(mktId) || health < h) return 0;
    }
    if (debtAtMark > base) emit WriteOffShortfall(mktId, user, debtAtMark - base);
  }

  function writeOffDebtAtMark(
    bytes32 mktId,
    address user,
    uint256 debt,
    uint256 base
  ) external onlyRole(MANAGER_ROLE) returns (uint256 debtAtMark) {
    debtAtMark = (debt * manager.riskPrice(mktId)) / 1e18;
    if (debtAtMark > base) emit WriteOffShortfall(mktId, user, debtAtMark - base);
  }

  function liquidationMode(
    bytes32 mktId
  ) external view returns (bool matched, bool writeOffOnly) {
    matched = _marketVaultState[mktId].matchedMode;
    writeOffOnly = matched && !isBornMatched[mktId];
  }

  function poolAccumulators(
    bytes32 mktId,
    bool isLong
  ) external view returns (uint256 accWad, uint256 scaleWad, uint256 epoch) {
    MarketVaultState storage s = _marketVaultState[mktId];
    epoch = s.longEpoch;
    if (isLong) {
      accWad = s.longPool.accPerNotionalWad;
      scaleWad = s.longScaleWad == 0 ? 1e18 : s.longScaleWad;
    } else {
      accWad = s.shortPool.accPerNotionalWad;
      scaleWad = 1e18;
    }
  }

  function settleCheckpoint(
    bytes32 mktId,
    int256 quote,
    uint256 acc0,
    uint256 s0,
    uint256 e0
  ) external view returns (Settlement memory r) {
    MarketVaultState storage s = _marketVaultState[mktId];
    r.epoch = s.longEpoch;
    if (s0 == 0) s0 = 1e18;
    if (quote < 0) {
      r.accWad = s.shortPool.accPerNotionalWad;
      r.scaleWad = 1e18;
      r.payment = (uint256(-quote) * (r.accWad - acc0) + s0 - 1) / s0;
      r.quote = quote;
      return r;
    }
    uint256 exp = uint256(quote);
    for (uint256 e = e0; e < r.epoch; ++e) {
      uint256 accT = longEpochTerminalAccWad[mktId][e];
      r.payment += (exp * (accT - acc0)) / s0;
      exp = (exp * longEpochTerminalScaleWad[mktId][e]) / s0;
      (acc0, s0) = (accT, 1e18);
      if (exp == 0) break;
    }
    r.accWad = s.longPool.accPerNotionalWad;
    r.scaleWad = s.longScaleWad == 0 ? 1e18 : s.longScaleWad;
    r.payment += (exp * (r.accWad - acc0)) / s0;
    r.quote = (r.scaleWad == s0 ? exp : (exp * r.scaleWad) / s0).toInt256();
  }

  function netExposureForMarket(bytes32 mktId) public view returns (int256 netExposure) {
    MarketVaultState storage m = _marketVaultState[mktId];
    netExposure =
      m.shortPool.totalNotionalWad.toInt256() -
      m.longPool.totalNotionalWad.toInt256();
  }

  function _accrueProtocolSettlementFee(
    bytes32 mktId,
    uint256 totalFees,
    int256 vaultFlow
  ) internal returns (uint256 lpFees) {
    if (totalFees == 0) return 0;
    (, uint256 shareWad) = manager.settlementFeeConfig();
    if (shareWad > 0) {
      uint256 protocolFee = (totalFees * shareWad) / 1e18;
      lpFees = totalFees - protocolFee;
      MarketVaultState storage s = _marketVaultState[mktId];
      int256 backing = s.totalAssets.toInt256() +
        s.vaultPnL +
        (vaultFlow > 0 ? vaultFlow : int256(0));
      if (backing < protocolFee.toInt256())
        protocolFee = backing > 0 ? uint256(backing) : 0;
      if (protocolFee > 0) {
        s.vaultPnL -= protocolFee.toInt256();
        manager.accrueProtocolFee(mktId, false, protocolFee);
        emit ProtocolSettlementFeeAccrued(mktId, protocolFee);
      }
    } else {
      lpFees = totalFees;
    }
  }

  function _abs(int x) internal pure returns (uint256 abs) {
    abs = x > 0 ? uint(x) : uint(-x);
  }

  function _accruePool(
    SidePool storage pool,
    uint256 delta
  ) private returns (uint256 realized) {
    pool.accPerNotionalWad += delta;
    realized = (delta * pool.totalNotionalWad) / 1e18;
  }

  function _accrueLongPool(
    MarketVaultState storage s,
    uint256 delta
  ) private returns (uint256 realized) {
    uint256 scale = s.longScaleWad;
    if (scale == 0 || scale == 1e18) {
      s.longPool.accPerNotionalWad += delta;
      return (delta * s.longPool.totalNotionalWad + 1e18 - 1) / 1e18;
    }
    uint256 num = scale * delta + s.longAccCarryWad;
    uint256 inc = num / 1e18;
    s.longAccCarryWad = num - inc * 1e18;
    if (inc == 0) return 0;
    s.longPool.accPerNotionalWad += inc;
    realized = (inc * s.longPool.totalNotionalWad + scale - 1) / scale;
  }

  function _accrueLongPoolNoCarry(
    MarketVaultState storage s,
    uint256 delta
  ) private returns (uint256 realized) {
    uint256 scale = s.longScaleWad;
    if (scale == 0 || scale == 1e18) {
      s.longPool.accPerNotionalWad += delta;
      return (delta * s.longPool.totalNotionalWad + 1e18 - 1) / 1e18;
    }
    uint256 inc = (scale * delta) / 1e18;
    if (inc == 0) return 0;
    s.longPool.accPerNotionalWad += inc;
    realized = (inc * s.longPool.totalNotionalWad + scale - 1) / scale;
  }

  function _executeWindDown(bytes32 mktId, MarketVaultState storage s) private {
    uint256 longN = s.longPool.totalNotionalWad;
    uint256 shortN = s.shortPool.totalNotionalWad;
    if (longN <= shortN) return;
    _applyLongTrim(mktId, s, longN - shortN, longN);
    emit WindDownExecuted(mktId, longN - shortN, s.longScaleWad);
  }

  function _applyLongTrim(
    bytes32 mktId,
    MarketVaultState storage s,
    uint256 q,
    uint256 longN
  ) private {
    uint256 survivors = longN - q;
    uint256 scale = s.longScaleWad == 0 ? 1e18 : s.longScaleWad;
    uint256 newScale = (scale * survivors) / longN;
    if (newScale < SCALE_FLOOR_WAD) {
      longEpochTerminalAccWad[mktId][s.longEpoch] = s.longPool.accPerNotionalWad;
      longEpochTerminalScaleWad[mktId][s.longEpoch] = newScale;
      unchecked {
        s.longEpoch += 1;
      }
      s.longScaleWad = 1e18;
      s.longPool.totalNotionalWad = newScale == 0 ? 0 : survivors;
      if (s.longAccCarryWad != 0) s.longAccCarryWad = 0;
      emit LongEpochAdvanced(mktId, s.longEpoch, q);
      return;
    }
    s.longScaleWad = newScale;
    s.longPool.totalNotionalWad = survivors;
  }

  function _scaleRayToNotional(uint256 ray) internal pure returns (uint256 notional) {
    return ray / 1e9;
  }

  function saturatingSub(uint256 x, uint256 y) internal pure returns (uint256 z) {
    assembly ("memory-safe") {
      z := mul(gt(x, y), sub(x, y))
    }
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  event BaseAccrued(bytes32 indexed mktId, int256 amount);

  event ParamSet(
    VaultParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );

  event FundingSettled(
    bytes32 indexed mktId,
    uint256 accPerLong,
    uint256 accPerShort,
    uint256 fees,
    uint256 phi
  );
  event MatchedModeEntered(bytes32 indexed mktId, uint256 phi);
  event WindDownExecuted(
    bytes32 indexed mktId,
    uint256 quoteTrimmed,
    uint256 newScaleWad
  );
  event WriteOffTrimmed(bytes32 indexed mktId, uint256 quoteTrimmed, uint256 newScaleWad);
  event LongEpochAdvanced(
    bytes32 indexed mktId,
    uint256 indexed newEpoch,
    uint256 quoteRetired
  );
  event ForfeitedBaseDistributed(bytes32 indexed mktId, uint256 toLongs, uint256 toVault);
  event DepositToVaultMarket(
    bytes32 indexed mktId,
    address indexed user,
    uint256 assetsDeposited,
    uint256 sharesReceived
  );
  event WithdrawFromVault(
    bytes32 indexed mktId,
    address indexed user,
    uint256 sharesBurned,
    uint256 assetsReceived
  );
  event EarlyWithdrawalFeeCharged(
    bytes32 indexed mktId,
    address indexed user,
    uint256 fee,
    uint256 feeShares
  );
  event DonationToVault(
    bytes32 indexed mktId,
    address indexed user,
    uint256 assetsDonated
  );
  event BadDebtWrittenOff(bytes32 indexed mktId, address indexed user, uint256 amount);
  event WriteOffShortfall(bytes32 indexed mktId, address indexed user, uint256 shortfall);
  event DefaultOpenInterestCapSet(
    uint256 oldCap,
    uint256 newCap,
    uint256 growthCeilingWad
  );
  event OpenInterestCapSet(
    bytes32 indexed mktId,
    uint256 openInterestCap,
    uint256 growthCeilingWad
  );
  event ProtocolSettlementFeeAccrued(bytes32 indexed mktId, uint256 value);
  event MarketSettledAtMaturity(
    bytes32 indexed mktId,
    int256 finalVaultPnl,
    int256 finalVaultAccrued
  );
}
