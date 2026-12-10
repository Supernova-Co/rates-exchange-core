// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { OrderBookBase } from "src/OrderBook/OrderBookBase.sol";
import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { Manager } from "src/Manager.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { TickBitmap } from "src/OrderBook/TickBitmap.sol";
import { Errors } from "src/libraries/Errors.sol";

contract OrderBook is AccessControl, OrderBookBase {
  using RateSwapVammLib for RateSwapVammLib.State;
  bytes32 public constant ROUTER_ROLE = keccak256("ROUTER_ROLE");
  bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

  bytes32 public constant GLOBAL_FEE_ROLE = keccak256("GLOBAL_FEE_ROLE");

  bool public isInitialized = true;

  mapping(bytes32 => Book) internal mktToBook;
  mapping(bytes32 => mapping(address => uint256[])) internal userOrders;
  mapping(bytes32 => mapping(address => mapping(uint256 => uint256)))
    internal userOrderIndex;

  uint256 public minimumSizeBase;
  uint256 public minimumSizeQuote;

  mapping(bytes32 => uint256) public mktIdToMakerFeeBps;
  uint256 public defaultMakerFeeBps;

  uint256 public maxOpenOrdersPerUser;

  uint256 public liquidationPremiumWad;

  function initialize(address _admin, address _manger, address _vamm) external {
    if (isInitialized) revert Errors.AlreadyInitialized();
    _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    manager = Manager(_manger);
    vamm = SuperRateSwapVAMMSingleton(_vamm);
    isInitialized = true;
    minimumSizeBase = minimumSizeQuote = 1_000e18;
    maxOpenOrdersPerUser = 64;
  }

  function createBook(
    bytes32 mktId,
    uint256 maturityTs,
    uint256 tickSpacingRay
  ) external {
    if (address(manager) != msg.sender) revert Errors.NeedsAuth();
    initBook({
      b: mktToBook[mktId],
      maturityTs: maturityTs,
      minIndexRay: 1e27,
      tickSpacingRay: tickSpacingRay
    });
    mktIdToMakerFeeBps[mktId] = defaultMakerFeeBps;
  }

  enum BookParam {
    MinimumSizeBase,
    MinimumSizeQuote,
    MakerFeeBps,
    DefaultMakerFeeBps,
    MaxOpenOrdersPerUser,
    LiquidationPremiumWad
  }

  function setParam(BookParam _param, bytes32 _mktId, uint256 _value) external {
    uint256 old;
    if (_param == BookParam.MinimumSizeBase) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      old = minimumSizeBase;
      minimumSizeBase = _value;
    } else if (_param == BookParam.MinimumSizeQuote) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      old = minimumSizeQuote;
      minimumSizeQuote = _value;
    } else if (_param == BookParam.MakerFeeBps) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_value > 10_000) revert Errors.FeeTooHigh();
      old = mktIdToMakerFeeBps[_mktId];
      mktIdToMakerFeeBps[_mktId] = _value;
    } else if (_param == BookParam.DefaultMakerFeeBps) {
      _checkRole(GLOBAL_FEE_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value > 10_000) revert Errors.FeeTooHigh();
      old = defaultMakerFeeBps;
      defaultMakerFeeBps = _value;
    } else if (_param == BookParam.MaxOpenOrdersPerUser) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0)) revert Errors.InvalidParam();
      if (_value == 0 || _value > 64) revert Errors.InvalidParam();
      old = maxOpenOrdersPerUser;
      maxOpenOrdersPerUser = _value;
    } else if (_param == BookParam.LiquidationPremiumWad) {
      _checkRole(DEFAULT_ADMIN_ROLE);
      if (_mktId != bytes32(0) || _value > 0.5e18) revert Errors.InvalidParam();
      old = liquidationPremiumWad;
      liquidationPremiumWad = _value;
    } else {
      revert Errors.InvalidParam();
    }
    emit ParamSet(_param, _mktId, old, _value);
  }

  function _requireNotMatured(bytes32 mktId) internal view {
    if (mktToBook[mktId].maturity <= block.timestamp) revert Errors.MktExpired();
  }

  function placeBid(
    bytes32 mktId,
    address user,
    uint256 limitRateRay,
    uint256 sizeBase
  ) external onlyRole(ROUTER_ROLE) returns (uint256 orderId, uint256 tick) {
    _requireNotMatured(mktId);
    if (sizeBase < minimumSizeBase) revert Errors.SizeTooSmall();
    if (limitRateRay >= type(uint128).max) revert Errors.PriceGtMax();
    uint256 snappedRateRay = snapRate(mktToBook[mktId], Side.Long, limitRateRay);
    if (snappedRateRay >= bestAsk(mktToBook[mktId]) && bestAsk(mktToBook[mktId]) > 0)
      revert Errors.CannotCrossBook();
    uint256 locked = sizeBase + (sizeBase * makerFeeBps(mktId) + 9_999) / 10_000;
    manager.debitBaseMarket(mktId, user, locked);
    (orderId, tick) = placeLimit(
      mktToBook[mktId],
      Side.Long,
      mktId,
      user,
      snappedRateRay,
      sizeBase
    );
    _addUserOrder(mktId, user, orderId);
    manager.recordOrderLock(mktId, user, orderId, locked, 0);
  }

  function placeAsk(
    bytes32 mktId,
    address user,
    uint256 limitRateRay,
    uint256 sizeQuote
  ) external onlyRole(ROUTER_ROLE) returns (uint256 orderId, uint256 tick) {
    _requireNotMatured(mktId);
    if (sizeQuote < minimumSizeQuote) revert Errors.SizeTooSmall();
    if (limitRateRay >= type(uint128).max) revert Errors.PriceGtMax();
    uint256 snappedRateRay = snapRate(mktToBook[mktId], Side.Short, limitRateRay);
    if (snappedRateRay <= bestBid(mktToBook[mktId])) revert Errors.CannotCrossBook();
    (uint locked, uint quoteLocked) = manager.debitQuoteMarket(
      mktId,
      user,
      sizeQuote,
      (snappedRateRay - 1e27) / 1e9
    );
    (orderId, tick) = placeLimit(
      mktToBook[mktId],
      Side.Short,
      mktId,
      user,
      snappedRateRay,
      sizeQuote
    );
    _addUserOrder(mktId, user, orderId);
    manager.recordOrderLock(mktId, user, orderId, locked, quoteLocked);
  }

  function cancel(
    bytes32 mktId,
    uint256 orderId,
    address user
  ) external onlyRole(ROUTER_ROLE) returns (uint256 remainingSize) {
    remainingSize = cancel(mktToBook[mktId], mktId, orderId, user);
    _removeUserOrder(mktId, user, orderId);
    manager.clearOrderLock(mktId, user, orderId);
  }

  function adminCancel(
    bytes32 mktId,
    uint256 orderId,
    address user
  ) external onlyRole(OPERATOR_ROLE) returns (uint256 remainingSize) {
    remainingSize = cancel(mktToBook[mktId], mktId, orderId, user);
    _removeUserOrder(mktId, user, orderId);
    manager.clearOrderLock(mktId, user, orderId);
  }

  function cancelAllOrders(
    bytes32 mktId,
    address user
  ) external returns (uint256 cancelledCount) {
    address sender = msg.sender;
    if (
      sender != address(manager) &&
      !hasRole(OPERATOR_ROLE, sender) &&
      !hasRole(ROUTER_ROLE, sender)
    ) revert Errors.NeedsAuth();
    uint256[] memory orderIds = userOrders[mktId][user];
    uint256 len = orderIds.length;
    if (len == 0) return (0);

    Book storage b = mktToBook[mktId];

    for (uint256 i = 0; i < len; ++i) {
      uint256 orderId = orderIds[i];
      cancel(b, mktId, orderId, user);
      manager.clearOrderLock(mktId, user, orderId);
      delete userOrderIndex[mktId][user][orderId];
    }

    delete userOrders[mktId][user];
    cancelledCount = len;
  }

  function _onOrderFullyFilled(
    bytes32 mktId,
    address user,
    uint256 orderId
  ) internal override {
    _removeUserOrder(mktId, user, orderId);
    manager.clearOrderLock(mktId, user, orderId);
  }

  function _addUserOrder(bytes32 mktId, address user, uint256 orderId) internal {
    uint256 idx = userOrders[mktId][user].length;
    if (maxOpenOrdersPerUser != 0 && idx >= maxOpenOrdersPerUser)
      revert Errors.TooManyOrders();
    userOrders[mktId][user].push(orderId);
    userOrderIndex[mktId][user][orderId] = idx + 1;
  }

  function _removeUserOrder(bytes32 mktId, address user, uint256 orderId) internal {
    uint256[] storage arr = userOrders[mktId][user];
    uint256 len = arr.length;
    if (len == 0) return;

    uint256 idxPlus = userOrderIndex[mktId][user][orderId];
    if (idxPlus == 0) {
      return;
    }
    uint256 idx = idxPlus - 1;

    uint256 lastId = arr[len - 1];
    arr[idx] = lastId;
    arr.pop();
    userOrderIndex[mktId][user][lastId] = idxPlus;
    delete userOrderIndex[mktId][user][orderId];
  }

  struct MktBuyParams {
    bytes32 mktId;
    uint256 sizeBase;
    uint256 maxRateRay;
    address taker;
    uint256 bestAskRay;
    bool stopAtBound;
    bool vammCrossover;
    uint256 levels;
  }

  function marketBuy(
    MktBuyParams memory params
  )
    public
    onlyRole(ROUTER_ROLE)
    returns (uint256 filled, uint256 effectivePrice, uint256 quoteTraded)
  {
    _requireNotMatured(params.mktId);
    manager.debitBaseMarket(params.mktId, params.taker, params.sizeBase);
    Book storage b = mktToBook[params.mktId];
    RateSwapVammLib.State memory m = vamm.marketsStruct(params.mktId);
    if (params.vammCrossover) m = m.decayFixed(m.price());
    FillCtx memory c = _newFillCtx(params.mktId, params.taker, Side.Long, m);
    while (params.sizeBase > 0) {
      params.bestAskRay = bestAsk(b);
      if (params.bestAskRay == 0) {
        if (params.stopAtBound) break;
        revert Errors.NoAsks();
      }
      if (params.bestAskRay > params.maxRateRay) {
        if (params.stopAtBound) break;
        revert Errors.PriceGtMax();
      }
      uint256 spotPrice = _spotFromRate(params.bestAskRay, m);
      uint256 feed = _netOfFee(params.sizeBase, m.feeBps);
      if (params.vammCrossover) {
        if (spotPrice == 0 || params.levels == 0) break;
        --params.levels;
        uint256 baseStar = RateSwapVammLib.sqrt((m.k / 1e18) * spotPrice);
        uint256 vammCap = baseStar > m.base ? baseStar - m.base : 0;
        if (vammCap >= feed) break;
        feed -= vammCap;
      }

      (uint256 f, ) = _matchAtTickLong(b, indexToTick(b, params.bestAskRay), feed, c);
      if (f == 0) {
        uint256 next = bestAsk(b);
        if (next == params.bestAskRay || next == 0 || next > params.maxRateRay) break;
        continue;
      }
      filled += _spent(f, params.sizeBase, m.feeBps);
      params.sizeBase -= _spent(f, params.sizeBase, m.feeBps);
    }
    _finishWalk(c);
    quoteTraded = c.quoteMoved;

    if (filled > 0) effectivePrice = ((filled * 1e27) / quoteTraded);
  }

  struct LiqBuyParams {
    bytes32 mktId;
    uint256 quoteDesired;
    uint256 maxRateRay;
    address taker;
    uint256 baseCap;
    bool vammCrossover;
  }

  function liquidationBuy(
    LiqBuyParams memory params
  ) external returns (uint256 quoteFilled, uint256 baseSpent) {
    if (msg.sender != address(manager)) revert Errors.OnlyManager();
    Book storage b = mktToBook[params.mktId];
    RateSwapVammLib.State memory m = vamm.marketsStruct(params.mktId);
    m.feeBps = 0;
    uint256 maxSpot = (manager.riskPrice(params.mktId) * (1e18 + liquidationPremiumWad)) /
      1e18;
    if (params.vammCrossover) m = m.decayFixed(m.price());
    FillCtx memory c = _newFillCtx(params.mktId, params.taker, Side.Long, m);
    c.quoteBudget = params.quoteDesired;
    uint256 levels = params.vammCrossover
      ? manager.router().routerSolverWindowTicks()
      : 0;

    while (c.baseMoved < params.baseCap && c.quoteMoved < params.quoteDesired) {
      uint256 askRay = bestAsk(b);
      if (askRay == 0 || askRay > params.maxRateRay) break;

      uint256 spotPrice = _spotFromRate(askRay, m);
      if (spotPrice == 0 || spotPrice > maxSpot) break;
      uint256 residual = params.quoteDesired - c.quoteMoved;
      if (params.vammCrossover) {
        if (levels == 0) break;
        --levels;
        uint256 quoteStar = RateSwapVammLib.sqrt((m.k / spotPrice) * 1e18);
        uint256 vammNet = quoteStar < m.quote ? m.quote - quoteStar : 0;
        if (vammNet >= residual) break;
        residual -= vammNet;
      }
      uint256 feed = (residual * spotPrice) / 1e18;
      uint256 baseLeft = _netOfFee(params.baseCap - c.baseMoved, m.feeBps);
      if (feed > baseLeft) feed = baseLeft;
      if (feed == 0) break;

      (uint256 f, ) = _matchAtTickLong(b, indexToTick(b, askRay), feed, c);
      if (f == 0) {
        if (bestAsk(b) == askRay) break;
        continue;
      }
    }
    _finishWalk(c);
    (quoteFilled, baseSpent) = (c.quoteMoved, c.baseMoved);
  }

  struct MktSellParams {
    bytes32 mktId;
    uint256 sizeQuote;
    uint256 minRateRay;
    address taker;
    uint256 bestBidRay;
    uint256 sizeBase;
    bool stopAtBound;
    bool vammCrossover;
    uint256 levels;
  }

  function marketSell(
    MktSellParams memory params
  )
    public
    onlyRole(ROUTER_ROLE)
    returns (uint256 filled, uint256 effectivePrice, uint256 quoteTraded)
  {
    _requireNotMatured(params.mktId);
    Book storage b = mktToBook[params.mktId];
    RateSwapVammLib.State memory m = vamm.marketsStruct(params.mktId);
    if (params.vammCrossover) m = m.decayFixed(m.price());
    FillCtx memory c = _newFillCtx(params.mktId, params.taker, Side.Short, m);
    c.quoteBudget = params.sizeQuote;
    while (c.quoteMoved < params.sizeQuote) {
      params.bestBidRay = bestBid(b);
      if (params.bestBidRay == 0) {
        if (params.stopAtBound) break;
        revert Errors.NoBids();
      }
      if (params.bestBidRay < params.minRateRay) {
        if (params.stopAtBound) break;
        revert Errors.PriceLtMin();
      }
      uint spotPrice;
      (params.sizeBase, spotPrice) = _getSpotFromBid(
        params.sizeQuote - c.quoteMoved,
        params.bestBidRay,
        m
      );
      if (params.vammCrossover) {
        if (spotPrice == 0 || params.levels == 0) break;
        --params.levels;
        uint256 quoteStar = RateSwapVammLib.sqrt((m.k / spotPrice) * 1e18);
        uint256 vammCap = quoteStar > m.quote ? quoteStar - m.quote : 0;
        if (vammCap >= params.sizeQuote - c.quoteMoved) break;
        params.sizeBase =
          ((params.sizeQuote - c.quoteMoved - vammCap) * spotPrice) /
          1e18;
      }
      if (params.sizeBase == 0) break;
      uint256 tick = indexToTick(b, params.bestBidRay);
      (uint256 fBase, ) = _matchAtTickShort(b, tick, params.sizeBase, c);
      if (fBase == 0) {
        uint256 next = bestBid(b);
        if (next == params.bestBidRay || next == 0 || next < params.minRateRay) break;
        continue;
      }
    }
    _finishWalk(c);
    (filled, quoteTraded) = (c.baseMoved, c.quoteMoved);

    if (filled > 0) effectivePrice = ((filled * 1e27) / quoteTraded);
  }

  function solveForBaseNeededForQuote(
    bytes32 mktId,
    uint256 quoteWanted
  ) public view returns (uint256 filled, uint256 effectivePrice, uint256 quoteTraded) {
    _requireNotMatured(mktId);
    Book storage b = mktToBook[mktId];
    RateSwapVammLib.State memory m = vamm.marketsStruct(mktId);
    if (quoteWanted == 0) return (0, 0, 0);

    uint256 _bestAsk = bestAsk(b);
    if (_bestAsk == 0) return (0, 0, 0);

    uint256 tick = indexToTick(b, _bestAsk);
    uint256 toConsume = b.sizeAsk;
    while (quoteWanted > 0 && toConsume > 0 && tick != type(uint256).max) {
      if (b.short[tick].totalSize == 0) {
        tick = TickBitmap.nextAtOrAbove(b.askL0, b.askL1, tick + 1);
        continue;
      }
      uint256 levelRay = tickToIndex(b, tick);
      uint256 spotPrice = _spotFromRate(levelRay, m);

      uint256 depthQuote = b.short[tick].totalSize;

      uint256 takeQuote = depthQuote < quoteWanted ? depthQuote : quoteWanted;
      if (takeQuote > toConsume) takeQuote = toConsume;

      toConsume -= takeQuote;
      quoteTraded += takeQuote;
      filled += (takeQuote * spotPrice) / 1e18;
      quoteWanted -= takeQuote;

      if (filled > 0) {
        effectivePrice = ((filled * 1e27) / quoteTraded);
      }

      if (quoteWanted > 0 && toConsume == 0) break;

      if (quoteWanted > 0) {
        tick = TickBitmap.nextAtOrAbove(b.askL0, b.askL1, tick + 1);
      }
    }
    if (filled > 0) {
      filled = _withFee(filled, m.feeBps);
      effectivePrice = (filled * 1e27) / quoteTraded;
    }
  }

  function quoteMarketSell(
    bytes32 mktId,
    uint256 sizeQuote,
    uint256 minRateRay
  ) external view returns (uint256 filled, uint256 effectivePrice, uint256 quoteTraded) {
    _requireNotMatured(mktId);
    Book storage b = mktToBook[mktId];
    RateSwapVammLib.State memory m = vamm.marketsStruct(mktId);
    if (sizeQuote == 0) return (0, 0, 0);

    uint256 _bestBid = bestBid(b);
    if (_bestBid == 0 || _bestBid < minRateRay) return (0, 0, 0);

    uint256 tick = indexToTick(b, _bestBid);
    uint256 remainingQuote = sizeQuote;
    uint256 toConsume = b.sizeBid;
    if (toConsume == 0) return (0, 0, 0);

    while (remainingQuote > 0 && toConsume > 0 && tick != type(uint256).max) {
      if (b.long[tick].totalSize == 0) {
        if (tick == 0) break;
        tick = TickBitmap.prevAtOrBelow(b.bidL0, b.bidL1, tick - 1);
        continue;
      }

      uint256 currentRate = tickToIndex(b, tick);
      if (currentRate < minRateRay) break;

      {
        (uint256 sizeBase, uint256 spotPrice) = _getSpotFromBid(
          remainingQuote,
          currentRate,
          m
        );
        if (spotPrice == 0) break;

        (uint256 fBase, uint256 netBase, uint256 quoteConsumed) = _quoteSellLevel(
          b.long[tick],
          sizeBase,
          remainingQuote,
          spotPrice,
          uint256(m.feeBps)
        );
        if (fBase == 0) break;

        filled += netBase;
        quoteTraded += quoteConsumed;
        remainingQuote -= quoteConsumed;
        toConsume -= fBase;
      }

      if (tick == 0) break;
      tick = TickBitmap.prevAtOrBelow(b.bidL0, b.bidL1, tick - 1);
    }

    if (filled > 0) {
      effectivePrice = ((filled * 1e27) / quoteTraded);
    }
  }

  function _getSpotFromBid(
    uint _sizeQuote,
    uint _bestBidRay,
    RateSwapVammLib.State memory m
  ) internal view returns (uint sizeBase, uint spotPrice) {
    spotPrice = _spotFromRate(_bestBidRay, m);
    sizeBase = (_sizeQuote * spotPrice) / 1e18;
  }

  function _spotFromRate(
    uint256 rateRay,
    RateSwapVammLib.State memory m
  ) internal view returns (uint256) {
    return m.impliedSpot((rateRay - 1e27) / 1e9, block.timestamp);
  }

  function hasUserOrders(bytes32 mktId, address user) external view returns (bool) {
    return userOrders[mktId][user].length > 0;
  }

  function getUserOrders(
    bytes32 mktId,
    address user
  ) external view returns (uint256[] memory) {
    return userOrders[mktId][user];
  }

  function getUserOrdersDetailed(
    bytes32 mktId,
    address user
  )
    external
    view
    returns (
      uint256[] memory orderIds,
      Side[] memory sides,
      uint256[] memory sizes,
      uint256[] memory ratesRay
    )
  {
    orderIds = userOrders[mktId][user];
    Book storage b = mktToBook[mktId];

    sides = new Side[](orderIds.length);
    sizes = new uint256[](orderIds.length);
    ratesRay = new uint256[](orderIds.length);

    for (uint256 i = 0; i < orderIds.length; i++) {
      uint256 id = orderIds[i];
      OrderBookBase.Location memory L = b.loc[id];
      if (!L.exists) {
        sides[i] = Side.Long;
        sizes[i] = 0;
        ratesRay[i] = 0;
        continue;
      }
      OrderBookBase.Queue storage q = (L.side == Side.Long)
        ? b.long[L.tick]
        : b.short[L.tick];
      OrderBookBase.Order storage o = q.orders[L.index];

      sides[i] = L.side;
      sizes[i] = o.size;
      ratesRay[i] = o.limitIndexRay;
    }
  }

  function depthAtTick(
    bytes32 mktId,
    bool isLong,
    uint256 tick
  ) external view returns (uint256) {
    return depthAtTick(mktToBook[mktId], isLong ? Side.Long : Side.Short, tick);
  }

  function getSizeBid(bytes32 mktId) external view returns (uint256) {
    return mktToBook[mktId].sizeBid;
  }

  function getSizeAsk(bytes32 mktId) external view returns (uint256) {
    return mktToBook[mktId].sizeAsk;
  }

  function getBestBidTick(bytes32 mktId) external view returns (uint256) {
    return mktToBook[mktId].bestBidTick;
  }

  function getBestAskTick(bytes32 mktId) external view returns (uint256) {
    return mktToBook[mktId].bestAskTick;
  }

  function bestBid(bytes32 mkt) external view returns (uint256 rateRay) {
    return bestBid(mktToBook[mkt]);
  }

  function bestAsk(bytes32 mkt) external view returns (uint256 rateRay) {
    return bestAsk(mktToBook[mkt]);
  }

  function depthAtBestBid(
    bytes32 mkt
  ) external view returns (uint256 tick, uint256 rateRay, uint256 depth) {
    Book storage b = mktToBook[mkt];

    rateRay = bestBid(b);
    if (rateRay == 0) {
      return (0, 0, 0);
    }

    tick = indexToTick(b, rateRay);
    depth = depthAtTick(b, Side.Long, tick);
  }

  function depthAtBestAsk(
    bytes32 mkt
  ) external view returns (uint256 tick, uint256 rateRay, uint256 depth) {
    Book storage b = mktToBook[mkt];

    rateRay = bestAsk(b);
    if (rateRay == 0) {
      return (0, 0, 0);
    }

    tick = indexToTick(b, rateRay);
    depth = depthAtTick(b, Side.Short, tick);
  }

  function bookConfig(
    bytes32 mktId
  ) external view returns (uint256 minRateRay, uint256 tickSpacingRay) {
    Book storage b = mktToBook[mktId];
    return (b.minIndexRay, b.tickSpacingRay);
  }

  function rateToTick(bytes32 mktId, uint256 rateRay) external view returns (uint256) {
    return indexToTick(mktToBook[mktId], rateRay);
  }

  function tickToRate(bytes32 mktId, uint256 tick) external view returns (uint256) {
    return tickToIndex(mktToBook[mktId], tick);
  }

  function snapRate(
    bytes32 mktId,
    Side side,
    uint256 rawRateRay
  ) external view returns (uint256) {
    return snapRate(mktToBook[mktId], side, rawRateRay);
  }

  function nextPopulatedAskTick(
    bytes32 mktId,
    uint256 fromTick
  ) external view returns (uint256) {
    Book storage b = mktToBook[mktId];
    return TickBitmap.nextAtOrAbove(b.askL0, b.askL1, fromTick);
  }

  function prevPopulatedBidTick(
    bytes32 mktId,
    uint256 fromTick
  ) external view returns (uint256) {
    Book storage b = mktToBook[mktId];
    return TickBitmap.prevAtOrBelow(b.bidL0, b.bidL1, fromTick);
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  function makerFeeBps(bytes32 mktId) public view override returns (uint256) {
    return mktIdToMakerFeeBps[mktId];
  }

  event ParamSet(
    BookParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );

  function _quoteSellLevel(
    Queue storage q,
    uint256 baseWanted,
    uint256 quoteLeft,
    uint256 spotPrice,
    uint256 feeBps
  ) private view returns (uint256 base, uint256 netBase, uint256 quote) {
    for (uint256 h = q.head; h != 0 && base < baseWanted; ) {
      Order storage o = q.orders[h - 1];
      uint256 t = o.size;
      if (t > baseWanted - base) t = baseWanted - base;
      uint256 capBase = ((quoteLeft - quote) * spotPrice) / 1e18;
      if (t > capBase) t = capBase;
      if (t == 0) break;
      uint256 quoteWei = (t * 1e18) / spotPrice;
      if (quoteWei * spotPrice < t * 1e18) quoteWei += 1;
      base += t;
      netBase += t - (t * feeBps) / 10_000;
      quote += quoteWei;
      h = o.next;
    }
  }

  function _netOfFee(uint256 budget, uint256 feeBps) internal pure returns (uint256) {
    return (budget * 10_000) / (10_000 + feeBps);
  }

  function _withFee(uint256 fill, uint256 feeBps) internal pure returns (uint256) {
    return (fill * (10_000 + feeBps) + 9_999) / 10_000;
  }

  function _spent(
    uint256 fill,
    uint256 budget,
    uint256 feeBps
  ) internal pure returns (uint256) {
    return fill == _netOfFee(budget, feeBps) ? budget : _withFee(fill, feeBps);
  }
}
