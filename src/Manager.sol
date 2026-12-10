// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Accumulator } from "src/oracle/Accumulator.sol";
import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { Vault } from "src/vAMM/Vault.sol";
import { OrderBook } from "src/OrderBook/OrderBook.sol";
import { ClearingHouse } from "src/ClearingHouse.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { RateSwapRouter } from "src/RateSwapRouter.sol";
import { Errors } from "src/libraries/Errors.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

contract Manager is AccessControl {
  using RateSwapVammLib for RateSwapVammLib.State;
  using SafeCast for uint256;
  using SafeCast for int256;

  bytes32 public constant MARKET_ROLE = keccak256("MARKET_ROLE");
  bytes32 public constant ROUTER_ROLE = keccak256("ROUTER_ROLE");
  bytes32 public constant LIQUIDATOR_ROLE = keccak256("LIQUIDATOR_ROLE");
  bytes32 public constant PROTOCOL_FEE_ROLE = keccak256("PROTOCOL_FEE_ROLE");
  bytes32 public constant GLOBAL_FEE_ROLE = keccak256("GLOBAL_FEE_ROLE");
  mapping(bytes32 => uint256) public mktIdToLtv;

  struct Position {
    uint256 base;
    uint256 poolDebtAccWad;
    int256 quote;
    uint256 lastAccrued;
    uint256 baseLockedForOrders;
    uint256 quoteLockedForOrders;
  }

  struct GlobalMarketState {
    address underlying;
    uint256 startRay;
    uint256 maturityTs;
    address collateral;
  }

  enum FeeType {
    SwapFee,
    SettlementFee,
    ForeclosureFee,
    LiquidationVaultFee
  }

  enum ManagerParam {
    LiquidationPenaltyE5,
    LiquidatorShareE5,
    LiquidationVaultShareE5,
    ForeclosurePremiumShareE5,
    DefaultSafeLtvNumeratorE5,
    OrderBookGranularity,
    IsForeclosureAllowed,
    SafeLtvNumeratorForMarket,
    MarginFloor,
    DefaultMarketLtv,
    MarketLtv,
    UserSafeLtvNumerator
  }

  enum LiquidationPath {
    Routed,
    WriteOff,
    Foreclose
  }

  bool public isInitialized = true;
  bool public isForeclosureAllowed;
  Accumulator public globalOracle;
  OrderBook public book;
  Vault public vault;
  ClearingHouse public clearingHouse;
  SuperRateSwapVAMMSingleton public vamm;
  mapping(bytes32 mktId => GlobalMarketState marketState) public marketToGlobalState;
  mapping(bytes32 => mapping(address => Position)) public positions;

  struct OrderLocks {
    uint256 baseLocked;
    uint256 quoteLocked;
  }
  mapping(bytes32 => mapping(uint256 => OrderLocks)) public orderLocks;

  uint256 public liquidationPenaltyE5;

  uint256 public liquidatorShareE5;

  uint256 public liquidationVaultShareE5;

  struct ProtocolFeeConfig {
    address recipient;
    uint256 shareWad;
  }

  ProtocolFeeConfig public swapFeeConfig;

  ProtocolFeeConfig public settlementFeeConfig;

  ProtocolFeeConfig public foreclosureFeeConfig;

  uint256 public orderBookGranularity;

  uint256 public defaultSafeLtvCheckNumeratorE5;

  mapping(bytes32 => uint256) public floorPrice;

  address private userBeingLiquidated;

  RateSwapRouter public router;

  uint256 public foreclosurePremiumShareE5;

  mapping(bytes32 => uint256) public safeLtvCheckNumeratorForMarket;

  mapping(bytes32 => mapping(address => uint256)) public scaleCheckpointWad;

  uint256 public constant WRITE_OFF_DUST_WAD = 1e15;

  uint256 public defaultMarketLtv;

  mapping(bytes32 => mapping(address => uint256)) public epochCheckpoint;

  mapping(address => uint256) public userSafeLtvNumerator;

  function initialize(address _guardian, address _oracle) external {
    if (isInitialized) revert Errors.AlreadyInitialized();
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    globalOracle = Accumulator(_oracle);
    isInitialized = true;
    liquidationPenaltyE5 = 0.01e5;
    liquidatorShareE5 = 0.1e5;
    orderBookGranularity = 0.0001e27;
    defaultSafeLtvCheckNumeratorE5 = 0.9e5;
    foreclosurePremiumShareE5 = 0.25e5;
    defaultMarketLtv = 0.75e5;
  }

  modifier onlyMarket() {
    _onlyMarket();
    _;
  }

  function _onlyMarket() private view {
    _checkRole(MARKET_ROLE);
  }

  function initMarket(
    bytes32 _mktId,
    address _collateral,
    address _underlying,
    uint256 _startTs,
    uint256 _maturity
  ) public onlyMarket returns (uint256 startRayIndex) {
    if (!globalOracle.isEpochAligned(_underlying, _startTs))
      revert Errors.StartNotEpochAligned();
    if (
      globalOracle.getEpochForTimestamp(_underlying, block.timestamp) -
        globalOracle.getEpochForTimestamp(_underlying, _startTs) >
      5
    ) revert Errors.CreationEpochMustBeL1Head();
    if (!clearingHouse.isWhitelistedCollateral(_collateral))
      revert Errors.CollateralNotAllowed();
    startRayIndex = globalOracle.getIndexAtTimestampForMarket(_underlying, _startTs);
    GlobalMarketState memory g = GlobalMarketState({
      underlying: _underlying,
      startRay: startRayIndex,
      maturityTs: _maturity,
      collateral: _collateral
    });
    marketToGlobalState[_mktId] = g;
    vault.initializeMarket(_mktId, _startTs, _maturity);
    book.createBook(_mktId, _maturity, orderBookGranularity);
    if (defaultMarketLtv == 0) revert Errors.InvalidMarketLtv();
    mktIdToLtv[_mktId] = defaultMarketLtv;
    safeLtvCheckNumeratorForMarket[_mktId] = defaultSafeLtvCheckNumeratorE5;
  }

  function writeBookPosition(
    bytes32 mktId,
    address user,
    Position memory p,
    bool check,
    uint256 orderId
  ) external onlyMarket returns (bool written) {
    _accrue(mktId, user);
    Position storage old = positions[mktId][user];
    if (check && !checkSolventAfterChange(mktId, user, old.quote, old.base, p))
      return false;
    if (orderId != 0) {
      OrderLocks storage l = orderLocks[mktId][orderId];
      if (old.quote > p.quote) {
        uint256 taken = uint256(old.quote - p.quote);
        (uint256 lq, uint256 agg) = _drawLock(
          taken,
          l.quoteLocked,
          p.quoteLockedForOrders
        );
        if (agg != 0 && p.quote < agg.toInt256() && taken > l.quoteLocked) return false;
        (l.quoteLocked, p.quoteLockedForOrders) = (lq, agg);
      }
      if (old.base > p.base) {
        (l.baseLocked, p.baseLockedForOrders) = _drawLock(
          old.base - p.base,
          l.baseLocked,
          p.baseLockedForOrders
        );
      }
    }
    p = _updateAccIndexIfSignFlip(mktId, true, user, p);
    positions[mktId][user] = p;
    return true;
  }

  function _updateAccIndexIfSignFlip(
    bytes32 mktId,
    bool bypassCheck,
    address user,
    Position memory p
  ) internal returns (Position memory) {
    int oldQuote = positions[mktId][user].quote;
    if (p.quote == 0) {
      p.poolDebtAccWad = 0;
      delete scaleCheckpointWad[mktId][user];
      delete epochCheckpoint[mktId][user];
    } else if ((oldQuote >= 0 && p.quote < 0) || (oldQuote <= 0 && p.quote > 0)) {
      (uint256 accNewSide, uint256 scaleWad, uint256 epoch) = vault.poolAccumulators(
        mktId,
        p.quote > 0
      );
      p.poolDebtAccWad = accNewSide;
      scaleCheckpointWad[mktId][user] = scaleWad == 1e18 ? 0 : scaleWad;
      if (epoch != 0) epochCheckpoint[mktId][user] = epoch;
    }

    int256 oldLong = oldQuote > 0 ? oldQuote : int256(0);
    int256 newLong = p.quote > 0 ? p.quote : int256(0);
    int256 oldShort = oldQuote < 0 ? -oldQuote : int256(0);
    int256 newShort = p.quote < 0 ? -p.quote : int256(0);

    int deltaLong = newLong - oldLong;
    int deltaShort = newShort - oldShort;
    vault.modifyTotalTally(mktId, bypassCheck, deltaLong, deltaShort);
    return p;
  }

  function depositToMarket(
    bytes32 mktId,
    address user,
    uint256 amountBase
  ) external onlyRole(ROUTER_ROLE) {
    clearingHouse.debit(marketToGlobalState[mktId].collateral, user, amountBase);
    positions[mktId][user].base += amountBase;
    emit DepositedToMarket(mktId, user, amountBase);
  }

  function withdrawFromMarket(
    bytes32 mktId,
    address user,
    uint256 amountBase
  ) external onlyRole(ROUTER_ROLE) {
    _accrue(mktId, user);
    positions[mktId][user].base -= amountBase;
    clearingHouse.credit(marketToGlobalState[mktId].collateral, user, amountBase);
    if (!_checkSolvency(positions[mktId][user], mktId, user, true))
      revert Errors.SolvencyCheckFailed();
    emit WithdrawnFromMarket(mktId, user, amountBase);
  }

  function accrueFeesBaseToVault(bytes32 mktId, uint256 feesBase) public onlyMarket {
    vault.accrueBase(mktId, feesBase.toInt256());
  }

  function accrueProtocolFee(
    bytes32 mktId,
    bool isSwap,
    uint256 baseFee
  ) external onlyMarket {
    ProtocolFeeConfig memory cfg = isSwap ? swapFeeConfig : settlementFeeConfig;
    if (_accrueProtocolFee(mktId, cfg.recipient, baseFee)) {
      emit ProtocolFeeAccrued(
        mktId,
        isSwap ? FeeType.SwapFee : FeeType.SettlementFee,
        0,
        baseFee
      );
    }
  }

  function _accrueProtocolFee(
    bytes32 mktId,
    address recipient,
    uint256 baseFee
  ) internal returns (bool accrued) {
    if (recipient == address(0) || baseFee == 0) return false;
    positions[mktId][recipient].base += baseFee;
    return true;
  }

  function writeVammPosition(
    bytes32 mktId,
    address user,
    Position memory p,
    int256 baseConsumed
  ) external onlyMarket {
    _accrue(mktId, user);
    int256 oldQuote = positions[mktId][user].quote;
    if (msg.sender != address(book)) {
      if (oldQuote - p.quote != 0) {
        vault.accrueBase(mktId, baseConsumed);
      }
    }
    p = _updateAccIndexIfSignFlip(mktId, false, user, p);
    positions[mktId][user] = p;
  }

  function debitBaseMarket(
    bytes32 mkt,
    address user,
    uint256 amount
  ) external onlyMarket returns (Position memory p) {
    _accrue(mkt, user);
    p = positions[mkt][user];
    uint baseAvail = p.base > p.baseLockedForOrders ? p.base - p.baseLockedForOrders : 0;
    if (baseAvail < amount) {
      uint diff = amount - baseAvail;
      clearingHouse.debit(marketToGlobalState[mkt].collateral, user, diff);
      p.base += diff;
      positions[mkt][user] = p;
    }
    return p;
  }

  function debitQuoteMarket(
    bytes32 mkt,
    address user,
    uint256 amount,
    uint256 limitApr
  ) external onlyMarket returns (uint256 defaultMargin, uint256 quoteLocked) {
    _accrue(mkt, user);
    Position memory p = positions[mkt][user];
    int quoteAvail = p.quote - p.quoteLockedForOrders.toInt256();
    if (quoteAvail > 0) {
      uint256 quoteFree = uint256(quoteAvail);
      quoteLocked = quoteFree < amount ? quoteFree : amount;
      if (quoteLocked == amount) return (0, quoteLocked);
    }
    uint256 posReq;
    {
      uint256 basis = _initialMarginBasis(mkt, 0);
      uint256 safeLtvE5 = _safeLtvE5(mkt, user);
      posReq = quoteAvail < 0
        ? _marginFromBasis(uint256(-quoteAvail), basis, safeLtvE5)
        : 0;
      if (limitApr != 0) {
        uint256 limitSpot = _limitSpot(mkt, limitApr);
        if (basis < limitSpot) basis = limitSpot;
      }
      defaultMargin = _marginFromBasis(amount - quoteLocked, basis, safeLtvE5);
    }
    uint baseAvail = p.base > p.baseLockedForOrders + posReq
      ? p.base - p.baseLockedForOrders - posReq
      : 0;
    if (defaultMargin > baseAvail) {
      uint diff = defaultMargin - baseAvail;
      clearingHouse.debit(marketToGlobalState[mkt].collateral, user, diff);
      p.base += diff;
      positions[mkt][user] = p;
    }
  }

  function topUpShortInitialMargin(
    bytes32 mkt,
    address user,
    Position memory p
  ) external onlyMarket returns (Position memory) {
    int256 lockedQuote = p.quoteLockedForOrders.toInt256();
    if (p.quote >= lockedQuote) return p;
    if (lockedQuote != 0) revert Errors.HasOpenOrders();
    uint256 required = _quoteInitialMargin(mkt, user, uint256(lockedQuote - p.quote), 0);
    uint256 baseFree = p.base > p.baseLockedForOrders
      ? p.base - p.baseLockedForOrders
      : 0;
    if (required > baseFree) {
      uint256 diff = required - baseFree;
      clearingHouse.debit(marketToGlobalState[mkt].collateral, user, diff);
      p.base += diff;
    }
    return p;
  }

  function recordOrderLock(
    bytes32 mktId,
    address user,
    uint256 orderId,
    uint256 baseAmt,
    uint256 quoteAmt
  ) external onlyMarket {
    Position storage p = positions[mktId][user];
    if (baseAmt > 0) {
      p.baseLockedForOrders += baseAmt;
    }
    if (quoteAmt > 0) {
      p.quoteLockedForOrders += uint256(quoteAmt);
    }

    orderLocks[mktId][orderId] = OrderLocks({
      baseLocked: baseAmt,
      quoteLocked: quoteAmt
    });

    emit OrderFundsLocked(mktId, user, orderId, baseAmt, quoteAmt);
  }

  function clearOrderLock(
    bytes32 mktId,
    address user,
    uint256 orderId
  ) external onlyMarket {
    _clearOrderLock(mktId, user, orderId);
  }

  function _drawLock(
    uint256 taken,
    uint256 locked,
    uint256 aggregate
  ) internal pure returns (uint256, uint256) {
    if (taken > locked) taken = locked;
    return (locked - taken, aggregate > taken ? aggregate - taken : 0);
  }

  function _clearOrderLock(bytes32 mktId, address user, uint256 orderId) internal {
    OrderLocks memory l = orderLocks[mktId][orderId];
    if (l.baseLocked > 0 || l.quoteLocked > 0) {
      Position storage p = positions[mktId][user];

      (, p.baseLockedForOrders) = _drawLock(
        l.baseLocked,
        l.baseLocked,
        p.baseLockedForOrders
      );
      (, p.quoteLockedForOrders) = _drawLock(
        l.quoteLocked,
        l.quoteLocked,
        p.quoteLockedForOrders
      );

      delete orderLocks[mktId][orderId];

      emit OrderFundsReleased(mktId, user, orderId, l.baseLocked, l.quoteLocked);
    }
  }

  function setVault(address _vault) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit VaultSet(address(vault), _vault);
    vault = Vault(_vault);
  }

  function setBook(address _book) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit OrderbookSet(address(book), _book);
    book = OrderBook(_book);
  }

  function setClearingHouse(address _house) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit ClearingHouseSet(address(clearingHouse), _house);
    clearingHouse = ClearingHouse(_house);
  }

  function setVirtualAmm(address _vamm) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit VammSet(address(vamm), _vamm);
    vamm = SuperRateSwapVAMMSingleton(_vamm);
  }

  function setRouter(address _router) external onlyRole(DEFAULT_ADMIN_ROLE) {
    emit RouterSet(address(router), _router);
    router = RateSwapRouter(_router);
  }

  function setParam(ManagerParam _param, bytes32 _mktId, uint256 _value) external {
    uint256 old;
    if (_param == ManagerParam.LiquidationPenaltyE5) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 0.1e5) revert Errors.InvalidLiquidationParams();
      old = liquidationPenaltyE5;
      liquidationPenaltyE5 = _value;
    } else if (_param == ManagerParam.LiquidatorShareE5) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 1e5) revert Errors.InvalidLiquidationParams();
      old = liquidatorShareE5;
      liquidatorShareE5 = _value;
    } else if (_param == ManagerParam.LiquidationVaultShareE5) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 1e5) revert Errors.InvalidLiquidationParams();
      old = liquidationVaultShareE5;
      liquidationVaultShareE5 = _value;
    } else if (_param == ManagerParam.ForeclosurePremiumShareE5) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 1e5) revert Errors.InvalidLiquidationParams();
      old = foreclosurePremiumShareE5;
      foreclosurePremiumShareE5 = _value;
    } else if (_param == ManagerParam.DefaultSafeLtvNumeratorE5) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value < 0.1e5 || _value >= 1e5) revert Errors.InvalidSafeLtvNumerator();
      old = defaultSafeLtvCheckNumeratorE5;
      defaultSafeLtvCheckNumeratorE5 = _value;
    } else if (_param == ManagerParam.OrderBookGranularity) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value < 0.00001e27 || _value > 1e27)
        revert Errors.InvalidOrderBookGranularity();
      old = orderBookGranularity;
      orderBookGranularity = _value;
    } else if (_param == ManagerParam.IsForeclosureAllowed) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      old = isForeclosureAllowed ? 1 : 0;
      isForeclosureAllowed = _value != 0;
    } else if (_param == ManagerParam.SafeLtvNumeratorForMarket) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_value < 0.1e5 || _value >= 1e5) revert Errors.InvalidSafeLtvNumerator();
      old = safeLtvCheckNumeratorForMarket[_mktId];
      safeLtvCheckNumeratorForMarket[_mktId] = _value;
    } else if (_param == ManagerParam.MarginFloor) {
      if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender) && !hasRole(MARKET_ROLE, msg.sender))
        revert Errors.NeedsAuth();
      old = floorPrice[_mktId];
      floorPrice[_mktId] = _value;
    } else if (_param == ManagerParam.DefaultMarketLtv) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value == 0 || _value > 1e5) revert Errors.InvalidMarketLtv();
      old = defaultMarketLtv;
      defaultMarketLtv = _value;
    } else if (_param == ManagerParam.MarketLtv) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_value == 0 || _value > 1e5) revert Errors.InvalidMarketLtv();
      old = mktIdToLtv[_mktId];
      mktIdToLtv[_mktId] = _value;
    } else if (
      _param == ManagerParam.UserSafeLtvNumerator &&
      _mktId != 0 &&
      uint256(_mktId) >> 160 == 0
    ) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_value != 0 && (_value < 0.1e5 || _value >= 1e5))
        revert Errors.InvalidSafeLtvNumerator();
      address user = address(uint160(uint256(_mktId)));
      old = userSafeLtvNumerator[user];
      userSafeLtvNumerator[user] = _value;
    } else {
      revert Errors.InvalidParam();
    }
    emit ParamSet(_param, _mktId, old, _value);
  }

  function setProtocolFeeConfig(
    FeeType _feeType,
    address _recipient,
    uint256 _share
  ) external onlyRole(PROTOCOL_FEE_ROLE) {
    if (_share > 1e18) revert Errors.InvalidProtocolFeeShare();
    if (_share != 0 && _recipient == address(0)) revert Errors.InvalidProtocolFeeShare();
    if (_feeType == FeeType.SwapFee) {
      swapFeeConfig = ProtocolFeeConfig(_recipient, _share);
    } else if (_feeType == FeeType.SettlementFee) {
      settlementFeeConfig = ProtocolFeeConfig(_recipient, _share);
    } else if (_feeType == FeeType.ForeclosureFee) {
      foreclosureFeeConfig = ProtocolFeeConfig(_recipient, _share);
    } else {
      revert Errors.InvalidParam();
    }
    emit ProtocolFeeConfigSet(_feeType, _recipient, _share);
  }

  function syncFunding(bytes32 mktId) public {
    GlobalMarketState storage g = marketToGlobalState[mktId];
    uint256 maturityTs = g.maturityTs;

    uint256 startTs = vault.lastAccrued(mktId);
    if (maturityTs < startTs) startTs = maturityTs;

    uint256 endTs = block.timestamp;
    if (maturityTs < endTs) endTs = maturityTs;
    endTs = startTs + ((endTs - startTs) / 12) * 12;
    if (endTs == startTs) return;

    uint256 _growthRay = globalOracle.getGrowthFloat(g.underlying, startTs, endTs);
    vault.settleFunding(mktId, _growthRay);
  }

  function accrueToCollateral(
    bytes32 mktId,
    address user
  ) public returns (int256 claimWad) {
    claimWad = _accrue(mktId, user);
    Position storage p = positions[mktId][user];
    if (p.quote >= 0) return claimWad;
    uint256 debtAtMark = vault.touchWriteOffCheck(mktId, user, uint256(-p.quote), p.base);
    if (debtAtMark == type(uint256).max) _terminateShort(mktId, user, false);
    else if (debtAtMark != 0) _writeOffAtDebt(mktId, user, p.base, debtAtMark);
  }

  function _accrue(bytes32 mktId, address user) internal returns (int256 claimWad) {
    syncFunding(mktId);
    Position storage p = positions[mktId][user];
    if (p.lastAccrued == 0) {
      p.lastAccrued = block.timestamp;
    }
    if (p.quote != 0) {
      claimWad = _settlePosition(mktId, user, p);
    }
    p.lastAccrued = block.timestamp;
  }

  function _settlePosition(
    bytes32 mktId,
    address user,
    Position storage p
  ) internal returns (int256 claimWad) {
    uint256 s0 = scaleCheckpointWad[mktId][user];
    if (s0 == 0) s0 = 1e18;
    uint256 e0 = epochCheckpoint[mktId][user];
    Vault.Settlement memory r = vault.settleCheckpoint(
      mktId,
      p.quote,
      p.poolDebtAccWad,
      s0,
      e0
    );
    if (e0 != r.epoch) epochCheckpoint[mktId][user] = r.epoch;
    if (r.accWad == p.poolDebtAccWad && r.scaleWad == s0 && r.quote == p.quote) return 0;
    claimWad = r.payment.toInt256();
    if (p.quote > 0) {
      if (r.payment > 0) p.base += r.payment;
      p.quote = r.quote;
    } else if (r.payment > 0) {
      claimWad = -claimWad;
      if (r.payment > p.base) {
        vault.accrueBadDebt(mktId, user, r.payment - p.base);
        claimWad = -p.base.toInt256();
        p.base = 0;
      } else {
        p.base -= r.payment;
      }
    }
    p.poolDebtAccWad = r.accWad;
    if (s0 != r.scaleWad) scaleCheckpointWad[mktId][user] = r.scaleWad;
    emit InterestSettledForPosition(
      mktId,
      user,
      p.quote,
      p.base,
      claimWad,
      p.lastAccrued
    );
  }

  function _writeOffAtDebt(
    bytes32 mktId,
    address user,
    uint256 base,
    uint256 debtAtMark
  ) internal returns (uint256 badDebtWad) {
    if (base > debtAtMark) {
      uint256 refund = base - debtAtMark;
      positions[mktId][user].base = debtAtMark;
      clearingHouse.credit(marketToGlobalState[mktId].collateral, user, refund);
      emit WriteOffEquityRefunded(mktId, user, refund);
    } else {
      badDebtWad = debtAtMark - base;
    }
    _terminateShort(mktId, user, true);
  }

  function _terminateShort(bytes32 mktId, address user, bool baseToLongs) internal {
    book.cancelAllOrders(mktId, user);
    uint256 pBase = positions[mktId][user].base;
    int256 pQuote = positions[mktId][user].quote;
    if (pBase > 0) {
      if (baseToLongs) vault.distributeBaseToLongs(mktId, pBase, uint256(-pQuote));
      else vault.accrueBase(mktId, pBase.toInt256());
    }

    Position memory cleared;
    _updateAccIndexIfSignFlip(mktId, true, user, cleared);
    delete positions[mktId][user];
    vault.writeOffTrim(mktId, uint256(-pQuote));

    emit ShortWrittenOff(mktId, user, msg.sender, uint256(-pQuote), pBase);
  }

  function fetchPosition(
    bytes32 mktId,
    address user
  ) external returns (Position memory p) {
    _accrue(mktId, user);
    return getPosition(mktId, user, false);
  }

  function liquidate(
    LiquidationPath _path,
    bytes32 _mktId,
    address _user,
    uint256 _percent1e18,
    uint256 _capitalInfusion
  ) external onlyRole(LIQUIDATOR_ROLE) returns (uint256 badDebtWad) {
    if (_path == LiquidationPath.Foreclose) {
      _foreclose(_mktId, _user, _capitalInfusion, _percent1e18);
      return 0;
    }
    if (_path == LiquidationPath.WriteOff) {
      if (_percent1e18 != 0 && _percent1e18 != 1e18)
        revert Errors.InvalidLiquidationParams();
    } else if (_percent1e18 > 1e18) {
      revert Errors.InvalidLiquidationParams();
    }

    book.cancelAllOrders(_mktId, _user);
    _accrue(_mktId, _user);
    Position memory p = positions[_mktId][_user];
    if (_checkSolvency(p, _mktId, _user, false)) revert Errors.NotUnderwater();

    (bool matched, bool writeOffOnly) = vault.liquidationMode(_mktId);
    if (_path == LiquidationPath.WriteOff || writeOffOnly) {
      if (_percent1e18 != 0 && _percent1e18 != 1e18)
        revert Errors.InvalidLiquidationParams();
      return
        _writeOffAtDebt(
          _mktId,
          _user,
          p.base,
          vault.writeOffDebtAtMark(_mktId, _user, uint256(-p.quote), p.base)
        );
    }

    return
      _liquidateRouted(_mktId, _user, p, _percent1e18, matched || _capitalInfusion != 0);
  }

  function _liquidateRouted(
    bytes32 mktId,
    address user,
    Position memory p,
    uint256 percent1e18,
    bool matched
  ) internal returns (uint256 badDebtWad) {
    uint baseIn;
    (baseIn, badDebtWad) = _closeRouted(mktId, user, p, percent1e18, matched);
    uint maxDue = (baseIn * liquidationPenaltyE5) / 1e5;
    uint256 baseNow = positions[mktId][user].base;
    if (baseNow > maxDue) {
      positions[mktId][user].base = baseNow - maxDue;
    } else {
      maxDue = baseNow;
      positions[mktId][user].base = 0;
    }
    uint256 liquidatorShare = (maxDue * liquidatorShareE5) / 1e5;
    uint256 protocolShare = maxDue - liquidatorShare;

    uint256 vaultShare = (protocolShare * liquidationVaultShareE5) / 1e5;
    protocolShare -= vaultShare;

    address collateral = marketToGlobalState[mktId].collateral;
    clearingHouse.credit(collateral, msg.sender, liquidatorShare);
    address recipient = swapFeeConfig.recipient;
    if (recipient == address(0)) {
      vaultShare += protocolShare;
      protocolShare = 0;
    }
    if (vaultShare > 0) {
      vault.accrueBase(mktId, vaultShare.toInt256());
      emit ProtocolFeeAccrued(mktId, FeeType.LiquidationVaultFee, 0, vaultShare);
    }
    if (protocolShare > 0) {
      clearingHouse.credit(collateral, recipient, protocolShare);
    }
    emit PositionLiquidated(mktId, user, msg.sender, baseIn, liquidatorShare);
  }

  function _foreclose(
    bytes32 mktId,
    address user,
    uint256 capitalInfusion,
    uint256 percent1e18
  ) internal {
    if (!isForeclosureAllowed) revert Errors.NotEnabled();
    if (msg.sender == user) revert Errors.CannotForecloseSelf();
    router.checkOpenOrders(mktId, msg.sender);
    if (percent1e18 > 0.25e18 || (0.1e18 > percent1e18 && percent1e18 != 0))
      revert Errors.InvalidLiquidationParams();

    book.cancelAllOrders(mktId, user);
    _accrue(mktId, user);
    _accrue(mktId, msg.sender);

    Position memory toTakeOver = positions[mktId][user];
    Position memory toGive = positions[mktId][msg.sender];

    if (_checkSolvency(toTakeOver, mktId, user, false)) revert Errors.NotUnderwater();

    clearingHouse.debit(
      marketToGlobalState[mktId].collateral,
      msg.sender,
      capitalInfusion
    );
    toGive.base += capitalInfusion;

    ForeclosureSplit memory split = _splitForeclosure(mktId, toTakeOver, percent1e18);

    {
      int256 quoteTaken = split.quoteTaken.toInt256();
      toGive.quote -= quoteTaken;
      toGive.base += split.takerBase;

      if (split.fee > 0) {
        _accrueProtocolFee(mktId, foreclosureFeeConfig.recipient, split.fee);
        emit ProtocolFeeAccrued(mktId, FeeType.ForeclosureFee, 0, split.fee);
      }

      Position memory taken;
      taken.quote = -quoteTaken;
      taken.base = split.takerBase + split.fee;
      emit UserForeclosed(mktId, user, msg.sender, taken);
    }
    if (split.refund > 0) emit ForeclosureEquityRefunded(mktId, user, split.refund);

    if (!_checkSolvency(toGive, mktId, msg.sender, true)) {
      revert Errors.SolvencyCheckFailed();
    }
    toGive = _updateAccIndexIfSignFlip(mktId, true, msg.sender, toGive);
    positions[mktId][msg.sender] = toGive;

    toTakeOver.quote = -split.userQuote.toInt256();
    toTakeOver.base = split.userBase;
    toTakeOver = _updateAccIndexIfSignFlip(mktId, true, user, toTakeOver);
    if (split.userQuote == 0) {
      if (split.userBase > 0) {
        clearingHouse.credit(marketToGlobalState[mktId].collateral, user, split.userBase);
      }
      delete positions[mktId][user];
    } else {
      positions[mktId][user] = toTakeOver;
    }
  }

  struct ForeclosureSplit {
    uint256 quoteTaken;
    uint256 userQuote;
    uint256 takerBase;
    uint256 userBase;
    uint256 refund;
    uint256 fee;
  }

  function _splitForeclosure(
    bytes32 mktId,
    Position memory p,
    uint256 percent1e18
  ) internal view returns (ForeclosureSplit memory s) {
    uint256 debt = uint256(-p.quote);
    bool full = percent1e18 == 0 || percent1e18 == 1e18;
    s.quoteTaken = full ? debt : (debt * percent1e18) / 1e18;
    if (s.quoteTaken == 0) revert Errors.InvalidLiquidationParams();
    s.userQuote = debt - s.quoteTaken;

    uint256 baseSlice = full ? p.base : (p.base * percent1e18) / 1e18;
    s.userBase = p.base - baseSlice;

    uint256 markValue = (s.quoteTaken * riskPrice(mktId)) / 1e18;
    uint256 equity = baseSlice > markValue ? baseSlice - markValue : 0;
    if (equity == 0 && !full) revert Errors.NoEquityForPartialForeclose();

    uint256 premium = (equity * foreclosurePremiumShareE5) / 1e5;
    s.refund = equity - premium;
    s.userBase += s.refund;

    ProtocolFeeConfig memory feeCfg = foreclosureFeeConfig;
    if (feeCfg.recipient != address(0)) {
      s.fee = (premium * feeCfg.shareWad) / 1e18;
    }
    s.takerBase = baseSlice - s.refund - s.fee;
  }

  function riskPrice(bytes32 mktId) public view returns (uint256) {
    if (vault.isMatchedMarket(mktId)) return _forwardRiskPrice(mktId);
    return vamm.getTimeWeightedPricePerMarketCurrent(mktId);
  }

  function isMatchedMarket(bytes32 mktId) external view returns (bool) {
    return vault.isMatchedMarket(mktId);
  }

  function _forwardRiskPrice(bytes32 mktId) internal view returns (uint256) {
    return vamm.getForwardMark(mktId, marketToGlobalState[mktId].underlying);
  }

  function getMaintenanceMargin(
    bytes32 mktId,
    address user
  ) external view returns (uint256) {
    uint256 price = riskPrice(mktId);
    Position memory p = positions[mktId][user];
    if (p.quote >= 0) return 0;
    uint variableLegDebt = (uint(-p.quote) * price) / 1e18;
    uint256 requiredBase = (variableLegDebt * 1e5) / mktIdToLtv[mktId];
    return requiredBase;
  }

  function getInitialMargin(bytes32 mktId, address user) external view returns (uint256) {
    Position memory p = positions[mktId][user];
    if (p.quote >= 0) return 0;
    return _quoteInitialMargin(mktId, user, uint256(-p.quote), 0);
  }

  function getLiquidationAPR(
    bytes32 mktId,
    address user
  ) external view returns (uint256) {
    uint256 ltvForMarket = mktIdToLtv[mktId];
    Position memory p = getPosition(mktId, user, true);
    if (p.quote >= 0) return 0;

    uint256 liquidationPrice = (p.base * ltvForMarket * 1e18) / (uint256(-p.quote) * 1e5);
    return vamm.getAprFromArbitraryPrice(mktId, liquidationPrice);
  }

  function swapFeeRecipientQuote(bytes32 mktId) external view returns (int256 q) {
    address recipient = swapFeeConfig.recipient;
    if (recipient == address(0)) return 0;
    return getPosition(mktId, recipient, true).quote;
  }

  function checkSolvent(
    bytes32 mktId,
    Position memory p,
    bool isSafeCheck
  ) external view returns (bool) {
    return _checkSolvency(p, mktId, address(0), isSafeCheck);
  }

  function checkSolventAfterChange(
    bytes32 mktId,
    address user,
    int256 quoteBefore,
    uint256 baseBefore,
    Position memory positionAfter
  ) public view returns (bool) {
    if (_checkSolvency(positionAfter, mktId, user, true)) return true;
    if (quoteBefore >= 0 || positionAfter.quote < quoteBefore) return false;
    uint256 debtBefore = uint256(-quoteBefore);
    uint256 debtAfter = uint256(-positionAfter.quote);
    bool healthNoWorse = debtAfter * baseBefore <= debtBefore * positionAfter.base;
    return healthNoWorse && _checkSolvency(positionAfter, mktId, user, false);
  }

  function getPosition(
    bytes32 mktId,
    address user,
    bool previewAccrued
  ) public view returns (Position memory p) {
    p = positions[mktId][user];
    if (!previewAccrued) return p;
    if (p.quote != 0) {
      Vault.Settlement memory r = vault.settleCheckpoint(
        mktId,
        p.quote,
        p.poolDebtAccWad,
        scaleCheckpointWad[mktId][user],
        epochCheckpoint[mktId][user]
      );
      if (p.quote > 0) {
        p.base += r.payment;
        p.quote = r.quote;
      } else {
        p.base = r.payment > p.base ? 0 : p.base - r.payment;
      }
      p.poolDebtAccWad = r.accWad;
    }
  }

  function quoteInitialMargin(
    bytes32 mkt,
    uint256 amount,
    uint256 limitApr
  ) external view returns (uint256) {
    return _quoteInitialMargin(mkt, address(0), amount, limitApr);
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  function _checkSolvency(
    Position memory p,
    bytes32 mktId,
    address user,
    bool isSafeCheck
  ) internal view returns (bool solvent) {
    if (p.quote >= 0) return true;
    uint256 price;
    uint256 ltvForMarket = mktIdToLtv[mktId];
    if (block.timestamp >= marketToGlobalState[mktId].maturityTs) {
      return true;
    } else if (isSafeCheck) {
      ltvForMarket = _safeLtvE5(mktId, user);
      price = _initialMarginBasis(mktId, 0);
    } else {
      price = riskPrice(mktId);
    }
    if (p.base == 0) return false;
    uint variableLegDebt = (uint(-p.quote) * price) / 1e18;
    uint health = (variableLegDebt * 1e5) / p.base;
    solvent = health <= ltvForMarket;
  }

  function _quoteInitialMargin(
    bytes32 mkt,
    address user,
    uint256 amount,
    uint256 limitApr
  ) internal view returns (uint256 requiredBase) {
    uint256 basis = _initialMarginBasis(mkt, limitApr);
    uint256 safeLtvE5 = _safeLtvE5(mkt, user);
    requiredBase = _marginFromBasis(amount, basis, safeLtvE5);
  }

  function _marginFromBasis(
    uint256 amount,
    uint256 basis,
    uint256 safeLtvE5
  ) internal pure returns (uint256) {
    return (((amount * basis) / 1e18) * 1e5 + safeLtvE5 - 1) / safeLtvE5;
  }

  function _safeLtvE5(bytes32 mkt, address user) internal view returns (uint256) {
    uint256 n = safeLtvCheckNumeratorForMarket[mkt];
    uint256 u = userSafeLtvNumerator[user];
    if (u > n) n = u;
    return (mktIdToLtv[mkt] * n) / 1e5;
  }

  function _limitSpot(bytes32 mktId, uint256 limitApr) internal view returns (uint256) {
    return
      vamm.getSpotFromAPRAtCurrentIndex(
        mktId,
        marketToGlobalState[mktId].underlying,
        limitApr
      );
  }

  function _initialMarginBasis(
    bytes32 mktId,
    uint256 limitApr
  ) internal view returns (uint256 basis) {
    basis = vault.isMatchedMarket(mktId)
      ? _forwardRiskPrice(mktId)
      : vamm.initialMarginMark(mktId, marketToGlobalState[mktId].underlying);
    uint256 floorP = floorPrice[mktId];
    if (basis < floorP) basis = floorP;
    if (limitApr != 0) {
      uint256 limitSpot = _limitSpot(mktId, limitApr);
      if (basis < limitSpot) basis = limitSpot;
    }
  }

  function _abs(int x) internal pure returns (uint256 abs) {
    abs = x > 0 ? uint(x) : uint(-x);
  }

  function _closeRouted(
    bytes32 mktId,
    address user,
    Position memory p,
    uint256 percent1e18,
    bool matched
  ) internal returns (uint256 totalBaseIn, uint256 badDebtWad) {
    uint256 quoteToClose = uint256(-p.quote);
    if (percent1e18 != 0 && percent1e18 != 1e18)
      quoteToClose = (quoteToClose * percent1e18) / 1e18;
    if (quoteToClose == 0) revert Errors.InvalidLiquidationParams();

    uint256 advance = vault.headroom(mktId);
    positions[mktId][user].base = p.base + advance;

    (, totalBaseIn) = book.liquidationBuy(
      OrderBook.LiqBuyParams({
        mktId: mktId,
        quoteDesired: quoteToClose,
        maxRateRay: type(uint256).max,
        taker: user,
        baseCap: p.base + advance,
        vammCrossover: !matched
      })
    );

    uint256 quoteFilled = (positions[mktId][user].quote - p.quote).toUint256();
    uint256 vammDeficit;
    if (matched) {
      if (quoteFilled + WRITE_OFF_DUST_WAD < quoteToClose)
        revert Errors.InsufficientBookDepth();
    } else if (quoteFilled < quoteToClose) {
      uint256 vammBaseIn;
      (vammBaseIn, vammDeficit) = _closeResidualOnVamm(
        mktId,
        user,
        percent1e18,
        quoteToClose - quoteFilled
      );
      totalBaseIn += vammBaseIn;
    }

    uint256 cap = vault.headroom(mktId);
    if (cap > advance) cap = advance;
    badDebtWad = _settleLiquidationDebt(mktId, user, advance, vammDeficit);
    if (badDebtWad > cap) revert Errors.BadDebtExceedsHeadroom();
  }

  function _closeResidualOnVamm(
    bytes32 mktId,
    address user,
    uint256 percent1e18,
    uint256 residual
  ) internal returns (uint256 baseIn, uint256 deficit) {
    Position memory p2 = positions[mktId][user];
    uint256 pct = 1e18;
    if (percent1e18 != 0 && percent1e18 != 1e18)
      pct = (residual * 1e18 - 1) / (-p2.quote).toUint256() + 1;
    (baseIn, deficit) = vamm.closeLiquidation(mktId, user, p2, pct);
  }

  function _settleLiquidationDebt(
    bytes32 mktId,
    address user,
    uint256 advance,
    uint256 deficit
  ) internal returns (uint256 badDebtWad) {
    if (advance != 0) {
      uint256 finalBase = positions[mktId][user].base;
      if (finalBase < advance) {
        deficit += advance - finalBase;
        positions[mktId][user].base = 0;
      } else {
        positions[mktId][user].base = finalBase - advance;
      }
    }
    if (deficit != 0) vault.accrueBadDebt(mktId, user, deficit);
    return deficit;
  }

  event PositionLiquidated(
    bytes32 indexed market,
    address indexed userLiquidated,
    address liquidator,
    uint256 amountClosed,
    uint256 premium
  );

  event ParamSet(
    ManagerParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );

  event ForeclosureEquityRefunded(
    bytes32 indexed market,
    address indexed user,
    uint256 refundBase
  );

  event VammSet(address oldVamm, address newVamm);

  event OrderbookSet(address oldOrderbook, address newOrderbook);

  event ClearingHouseSet(address oldClearingHouse, address newClearingHouse);

  event VaultSet(address oldVault, address newVault);

  event UserForeclosed(
    bytes32 indexed market,
    address indexed userLiquidated,
    address liquidator,
    Position positionTaken
  );

  event DepositedToMarket(bytes32 indexed mktId, address indexed user, uint256 amount);

  event OrderFundsLocked(
    bytes32 indexed mktId,
    address indexed user,
    uint256 indexed orderId,
    uint256 baseAmt,
    uint256 quoteAmt
  );

  event OrderFundsReleased(
    bytes32 indexed mktId,
    address indexed user,
    uint256 indexed orderId,
    uint256 baseAmt,
    uint256 quoteAmt
  );

  event WithdrawnFromMarket(bytes32 indexed mktId, address indexed user, uint256 amount);

  event InterestSettledForPosition(
    bytes32 indexed mktId,
    address indexed user,
    int256 exposureQuote,
    uint256 baseInMarket,
    int256 deltaBase,
    uint256 lastAccrued
  );

  event ShortWrittenOff(
    bytes32 indexed mktId,
    address indexed user,
    address caller,
    uint256 quoteCancelled,
    uint256 baseSeized
  );

  event WriteOffEquityRefunded(
    bytes32 indexed mktId,
    address indexed user,
    uint256 refundBase
  );

  event ProtocolFeeConfigSet(FeeType feeType, address recipient, uint256 shareWad);

  event ProtocolFeeAccrued(
    bytes32 indexed mktId,
    FeeType feeType,
    int256 quoteFee,
    uint256 baseFee
  );

  event RouterSet(address oldRouter, address newRouter);
}
