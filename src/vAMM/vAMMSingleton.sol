// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { ClearingHouse } from "src/ClearingHouse.sol";
import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Manager } from "src/Manager.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Accumulator } from "src/oracle/Accumulator.sol";

contract SuperRateSwapVAMMSingleton is AccessControl {
  using RateSwapVammLib for RateSwapVammLib.State;
  using SafeCast for uint256;

  bytes32 public constant ROUTER_ROLE = keccak256("ROUTER_ROLE");

  bytes32 public constant DEPLOYER_ROLE = keccak256("DEPLOYER_ROLE");

  bytes32 public constant GLOBAL_FEE_ROLE = keccak256("GLOBAL_FEE_ROLE");

  uint256 public constant DEFAULT_MIN_PRICE_WINDOW = 15 minutes;

  uint256 internal constant EPOCH = 12;

  uint256 internal constant LIQ_CAP_DUST_BASE = 1e6;

  bytes32 private constant TWAP_CACHE_NS = keccak256("superRateSwap.vamm.twapCache");

  uint256 public constant MIN_PRICE_WINDOW = 5 * EPOCH;
  uint256 public constant MAX_PRICE_WINDOW = 6 hours;

  bool public isInitialized = true;

  enum VammParam {
    FeeForMarket,
    MinPriceWindowTwap,
    DefaultMaxTwapDivergence,
    MarketMaxTwapDivergence,
    DefaultMinPriceWindowTwap
  }

  struct Print {
    uint timestamp;
    uint256 p;
  }

  mapping(bytes32 => Print[]) public prints;

  mapping(bytes32 => uint256) public lastPrint;

  mapping(bytes32 => uint256) public minPriceWindow;

  mapping(bytes32 => RateSwapVammLib.State) internal markets;

  ClearingHouse public clearingHouse;

  Manager public manager;

  uint256 public defaultMaxTwapDivergenceAprWad;

  mapping(bytes32 => uint256) public maxTwapDivergenceAprWad;

  uint256 public defaultMinPriceWindow;

  function initialize(
    address _guardian,
    address _manager,
    address _clearingHouse
  ) external {
    if (isInitialized) revert Errors.AlreadyInitialized();
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    _grantRole(DEPLOYER_ROLE, _guardian);
    manager = Manager(_manager);
    clearingHouse = ClearingHouse(_clearingHouse);
    defaultMaxTwapDivergenceAprWad = 0.015e18;
    isInitialized = true;
  }

  function createMarket(
    address collateral,
    address underlying,
    string memory tokenA,
    string memory tokenB,
    uint256 tokenAInitial,
    uint256 tokenBInitial,
    uint256 start,
    uint256 maturity,
    uint16 fee,
    uint256 marginFloor,
    bool bornMatched
  ) external onlyRole(DEPLOYER_ROLE) returns (bytes32 key) {
    key = keccak256(abi.encode(underlying, tokenA, tokenB, start, maturity, fee));
    if (markets[key].maturity != 0) revert Errors.ExistingMarket();
    if (start > block.timestamp || start >= maturity || maturity < block.timestamp)
      revert Errors.MktExpired();
    if (fee > 5_000) revert Errors.InvalidFee();
    markets[key] = RateSwapVammLib.init({
      base: tokenAInitial,
      quote: tokenBInitial,
      feeBps: fee,
      tokenQuote: tokenB,
      tokenBase: tokenA,
      maturity: maturity,
      startIndexRay: 0,
      start: start
    });
    markets[key].startIndexRay = manager.initMarket(
      key,
      collateral,
      underlying,
      start,
      maturity
    );
    if (bornMatched) manager.vault().initializeBornMatched(key);
    {
      uint256 window = defaultMinPriceWindow;
      minPriceWindow[key] = window == 0 ? DEFAULT_MIN_PRICE_WINDOW : window;
    }
    maxTwapDivergenceAprWad[key] = defaultMaxTwapDivergenceAprWad;
    lastPrint[key] = _qNow(start);
    RateSwapVammLib.State memory m = markets[key];
    m = m.decayFixed(m.price());
    prints[key].push(Print({ timestamp: 0, p: m.impliedAPR(m.price()) }));
    manager.setParam(Manager.ManagerParam.MarginFloor, key, marginFloor);
    emit MarketCreated(key, markets[key]);
  }

  function setParam(VammParam _param, bytes32 _mktId, uint256 _value) external {
    uint256 old;
    if (_param == VammParam.FeeForMarket) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_value > 5_000) revert Errors.InvalidFee();
      if (markets[_mktId].maturity == 0) revert Errors.InvalidParam();
      old = markets[_mktId].feeBps;
      markets[_mktId].feeBps = uint16(_value);
      _dropTwapCache(_mktId);
    } else if (_param == VammParam.MinPriceWindowTwap) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (markets[_mktId].maturity == 0) revert Errors.InvalidParam();
      if (_value < MIN_PRICE_WINDOW || _value > MAX_PRICE_WINDOW)
        revert Errors.InvalidTimestamps();
      old = minPriceWindow[_mktId];
      minPriceWindow[_mktId] = _value;
      _dropTwapCache(_mktId);
    } else if (_param == VammParam.DefaultMaxTwapDivergence) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      old = defaultMaxTwapDivergenceAprWad;
      defaultMaxTwapDivergenceAprWad = _value;
    } else if (_param == VammParam.MarketMaxTwapDivergence) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (markets[_mktId].maturity == 0) revert Errors.InvalidParam();
      old = maxTwapDivergenceAprWad[_mktId];
      maxTwapDivergenceAprWad[_mktId] = _value;
    } else if (_param == VammParam.DefaultMinPriceWindowTwap) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value != 0 && (_value < MIN_PRICE_WINDOW || _value > MAX_PRICE_WINDOW))
        revert Errors.InvalidTimestamps();
      old = defaultMinPriceWindow;
      defaultMinPriceWindow = _value;
    } else {
      revert Errors.InvalidParam();
    }
    emit ParamSet(_param, _mktId, old, _value);
  }

  function swap(
    bytes32 mktId,
    bool isBuy,
    uint256 amountIn,
    uint256 minAmountOut,
    address user
  ) external onlyRole(ROUTER_ROLE) returns (uint out) {
    RateSwapVammLib.State memory m = markets[mktId];
    if (m.maturity <= block.timestamp) revert Errors.MktExpired();
    m = m.decayFixed(m.price());
    _recordPrint(mktId, m);
    uint baseStart = m.base;
    Manager.Position memory p;
    if (isBuy) {
      (uint quoteOut, uint feesBase) = m.swapBaseIn(amountIn);
      if (quoteOut < minAmountOut) revert Errors.NotEnoughOut();
      if (quoteOut == 0) return 0;
      p = manager.debitBaseMarket(mktId, user, amountIn);
      markets[mktId] = m;
      _dropTwapCache(mktId);
      p.quote += quoteOut.toInt256();
      p.base -= amountIn;
      out = quoteOut;
      _distributeSwapFees(mktId, feesBase);
    } else {
      (uint baseOut, uint feesBase) = m.swapQuoteIn(amountIn);
      if (baseOut < minAmountOut) revert Errors.NotEnoughOut();
      if (baseOut == 0) return 0;
      p = manager.fetchPosition(mktId, user);
      markets[mktId] = m;
      _dropTwapCache(mktId);
      p.quote -= amountIn.toInt256();
      p.base += baseOut;
      p = manager.topUpShortInitialMargin(mktId, user, p);
      out = baseOut;
      _distributeSwapFees(mktId, feesBase);
    }
    int256 baseDiff = m.base.toInt256() - baseStart.toInt256();
    manager.writeVammPosition(mktId, user, p, baseDiff);

    emit SwapExecuted(mktId, user, isBuy, amountIn, out);
  }

  function closeLiquidation(
    bytes32 mktId,
    address user,
    Manager.Position memory p,
    uint256 percent1e18
  ) external returns (uint256, uint256) {
    if (msg.sender != address(manager)) revert Errors.OnlyManager();
    if (manager.vault().isMatchedMarket(mktId)) revert Errors.VammDisabledInMatchedMode();
    return _closePosition(mktId, user, p, percent1e18);
  }

  function syncMarket(bytes32 mktId) public {
    RateSwapVammLib.State memory m = markets[mktId];
    markets[mktId] = m.decayFixed(m.price());
    _dropTwapCache(mktId);
  }

  function _closePosition(
    bytes32 mktId,
    address user,
    Manager.Position memory p,
    uint256 percent1e18
  ) internal returns (uint amountIn, uint deficit) {
    RateSwapVammLib.State memory m = markets[mktId];
    if (m.maturity <= block.timestamp) revert Errors.MktExpired();
    uint256 maxPrice = (manager.riskPrice(mktId) *
      (1e18 + manager.book().liquidationPremiumWad())) / 1e18;
    m = m.decayFixed(m.price());
    _recordPrint(mktId, m);
    m.feeBps = 0;
    uint256 baseStart = m.base;
    int256 quoteToClose = p.quote;
    if (percent1e18 != 0 && percent1e18 != 1e18)
      quoteToClose = (quoteToClose * percent1e18.toInt256()) / 1e18;
    if (quoteToClose == 0) revert Errors.ZeroCloseAmount();
    if (quoteToClose < 0) {
      uint baseIn = m.solveBaseInForQuoteOut(true, uint256(-quoteToClose));
      (uint quoteOut, uint feesBase) = m.swapBaseIn(baseIn);
      if ((baseIn - feesBase) * 1e18 > (maxPrice * quoteOut) + LIQ_CAP_DUST_BASE * 1e18)
        revert Errors.LiquidationSlippageExceeded();
      p.quote += quoteOut.toInt256();
      if (p.base < baseIn) {
        deficit = baseIn - p.base;
        p.base = 0;
      } else {
        p.base -= baseIn;
      }
      m.feeBps = markets[mktId].feeBps;
      markets[mktId] = m;
      _dropTwapCache(mktId);
      amountIn = baseIn;
      _distributeSwapFees(mktId, feesBase);
      emit SwapExecuted(mktId, user, true, amountIn, quoteOut);
    }
    int256 baseDiff = m.base.toInt256() - baseStart.toInt256();
    manager.writeVammPosition(mktId, user, p, baseDiff);
    if (percent1e18 == 0 || percent1e18 == 1e18) {
      emit PositionClosed(mktId, user);
    } else {
      emit PositionPartiallyClosed(mktId, user, amountIn);
    }
  }

  function _recordPrint(bytes32 mktId, RateSwapVammLib.State memory m) internal {
    uint256 qNow = _qNow(m.start);
    if (lastPrint[mktId] != qNow) {
      Print[] storage printsPerMkt = prints[mktId];
      printsPerMkt.push(
        Print({ timestamp: lastPrint[mktId], p: m.impliedAPR(m.price()) })
      );
      lastPrint[mktId] = qNow;
      _dropTwapCache(mktId);
    }
  }

  function _twapCacheSlot(bytes32 mktId) internal view returns (bytes32) {
    return keccak256(abi.encode(TWAP_CACHE_NS, mktId, block.timestamp));
  }

  function _dropTwapCache(bytes32 mktId) internal {
    bytes32 slot = _twapCacheSlot(mktId);
    assembly {
      tstore(slot, 0)
    }
  }

  function _qNow(uint256 start) internal view returns (uint256) {
    return start + ((block.timestamp - start) / EPOCH) * EPOCH;
  }

  function _distributeSwapFees(bytes32 mktId, uint256 feesBase) internal {
    if (feesBase == 0) return;
    (, uint256 shareWad) = manager.swapFeeConfig();
    if (shareWad > 0) {
      uint256 pBase = (feesBase * shareWad) / 1e18;
      if (pBase > 0) manager.accrueProtocolFee(mktId, true, pBase);
      feesBase -= pBase;
    }
    if (feesBase > 0) manager.accrueFeesBaseToVault(mktId, feesBase);
  }

  function _getTimeWeightedPricePerMarket(
    bytes32 mktId
  ) internal view returns (uint weightedPrice) {
    Print[] storage printsPerMkt = prints[mktId];
    RateSwapVammLib.State memory m = markets[mktId];
    uint len = printsPerMkt.length;

    uint tStart = block.timestamp - minPriceWindow[mktId];

    uint sumPrice;
    uint windows;

    uint tEnd = lastPrint[mktId];
    {
      uint qNow = _qNow(m.start);
      uint overlapStart = tEnd > tStart ? tEnd : tStart;
      if (qNow > overlapStart) {
        uint dt = qNow - overlapStart;
        sumPrice += m.price() * dt;
        windows += dt;
      }
    }

    for (uint i = len; i > 0 && tEnd > tStart; --i) {
      Print memory p = printsPerMkt[i - 1];
      uint segStart = p.timestamp;
      uint overlapStart = segStart > tStart ? segStart : tStart;
      if (tEnd > overlapStart) {
        uint dt = tEnd - overlapStart;
        sumPrice += m.impliedSpot(p.p, m.lastDecay) * dt;
        windows += dt;
      }
      if (segStart < tStart) break;
      tEnd = segStart;
    }

    if (windows == 0) return m.impliedSpot(printsPerMkt[len - 1].p, m.lastDecay);
    return sumPrice / windows;
  }

  function getTimeWeightedPricePerMarketCurrent(
    bytes32 mktId
  ) public view returns (uint weightedPrice) {
    bytes32 slot = _twapCacheSlot(mktId);
    assembly {
      weightedPrice := tload(slot)
    }
    if (weightedPrice == 0)
      weightedPrice = markets[mktId].decayPrice(_getTimeWeightedPricePerMarket(mktId));
  }

  function cacheTwap(bytes32 mktId) external {
    if (manager.vault().isMatchedMarket(mktId)) return;
    bytes32 slot = _twapCacheSlot(mktId);
    uint256 cached;
    assembly {
      cached := tload(slot)
    }
    if (cached != 0) return;
    cached = markets[mktId].decayPrice(_getTimeWeightedPricePerMarket(mktId));
    assembly {
      tstore(slot, cached)
    }
  }

  function getPrice(bytes32 mktId) external view returns (uint256) {
    RateSwapVammLib.State memory m = markets[mktId];
    return m.decayFixed(m.price()).price();
  }

  function initialMarginMark(
    bytes32 mktId,
    address underlying
  ) external view returns (uint256 price) {
    RateSwapVammLib.State memory m = markets[mktId];
    price = getTimeWeightedPricePerMarketCurrent(mktId);
    uint256 spotP = m.decayFixed(m.price()).price();
    if (spotP > price) price = spotP;
    try manager.globalOracle().getForwardLookingRateForMarket(underlying) returns (
      uint256 rate
    ) {
      uint256 fwdP = getSpotFromAPRAtCurrentIndex(mktId, underlying, rate);
      if (fwdP > price) price = fwdP;
    } catch (bytes memory reason) {
      if (bytes4(reason) != Errors.StaleForwardRate.selector) {
        assembly {
          revert(add(reason, 32), mload(reason))
        }
      }
    }
  }

  function getMaturity(bytes32 mktId) external view returns (uint256) {
    return markets[mktId].maturity;
  }

  function solveForBaseNeededForQuote(
    bytes32 mktId,
    uint quoteOut,
    bool includeFee
  ) external view returns (uint256 baseIn) {
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    return m.solveBaseInForQuoteOut(!includeFee, quoteOut);
  }

  function twapDivergenceState(
    bytes32 mktId
  ) external view returns (uint256 divergenceAprWad, uint256 boundAprWad) {
    boundAprWad = maxTwapDivergenceAprWad[mktId];
    if (boundAprWad == 0) return (0, 0);
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    uint256 spotAprWad = m.impliedAPR(m.price());
    uint256 twapAprWad = m.impliedAPR(getTimeWeightedPricePerMarketCurrent(mktId));
    divergenceAprWad = spotAprWad > twapAprWad
      ? spotAprWad - twapAprWad
      : twapAprWad - spotAprWad;
  }

  function getSpotFromAPR(
    bytes32 mktId,
    uint256 apr1e18,
    uint256 timestamp
  ) public view returns (uint256) {
    return
      markets[mktId].impliedSpot(apr1e18, timestamp == 0 ? block.timestamp : timestamp);
  }

  function getForwardMark(
    bytes32 mktId,
    address underlying
  ) external view returns (uint256) {
    return
      getSpotFromAPRAtCurrentIndex(
        mktId,
        underlying,
        manager.globalOracle().getForwardLookingRateForMarket(underlying)
      );
  }

  function getSpotFromAPRAtCurrentIndex(
    bytes32 mktId,
    address underlying,
    uint256 apr1e18
  ) public view returns (uint256) {
    RateSwapVammLib.State storage m = markets[mktId];
    uint256 nowRay = manager.globalOracle().getIndexAtTimestampForMarket(
      underlying,
      manager.vault().lastAccrued(mktId)
    );
    return (m.impliedSpot(apr1e18, block.timestamp) * nowRay) / m.startIndexRay;
  }

  function getVammImpliedAPR(bytes32 mktId) external view returns (uint256 apr1e18) {
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    return m.impliedAPR(m.price());
  }

  function getAprFromArbitraryPrice(
    bytes32 mktId,
    uint256 priceQuote
  ) external view returns (uint256) {
    return markets[mktId].impliedAPR(priceQuote);
  }

  function marketsStruct(
    bytes32 id
  ) external view returns (RateSwapVammLib.State memory m) {
    return markets[id];
  }

  function getReserves(bytes32 mktId) external view returns (uint256 q, uint256 b) {
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    return (m.quote, m.base);
  }

  function swapQuoteIn(
    bytes32 mktId,
    uint256 quoteIn,
    bool includeFee
  ) external view returns (uint256 baseOut) {
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    uint256 fee;
    (baseOut, fee) = m.swapQuoteIn(quoteIn);
    if (includeFee) baseOut += fee;
  }

  function swapBaseIn(
    bytes32 mktId,
    uint256 baseIn
  ) external view returns (uint256 quoteOut) {
    RateSwapVammLib.State memory m = markets[mktId];
    m = m.decayFixed(m.price());
    (quoteOut, ) = m.swapBaseIn(baseIn);
  }

  function getFee(bytes32 mktId) external view returns (uint256 feeBps) {
    return markets[mktId].feeBps;
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  event SwapExecuted(
    bytes32 indexed marketId,
    address indexed user,
    bool indexed isBuy,
    uint256 amountIn,
    uint256 amountOut
  );

  event PositionClosed(bytes32 indexed marketId, address indexed user);

  event PositionPartiallyClosed(
    bytes32 indexed marketId,
    address indexed user,
    uint256 amountIn
  );

  event ParamSet(
    VammParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );

  event MarketCreated(bytes32 indexed mktId, RateSwapVammLib.State s);
}
