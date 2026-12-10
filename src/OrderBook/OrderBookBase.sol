// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Manager } from "src/Manager.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { IndexTicksRay } from "src/libraries/IndexTickRays.sol";
import { TickBitmap } from "src/OrderBook/TickBitmap.sol";
import { Errors } from "src/libraries/Errors.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

abstract contract OrderBookBase {
  using RateSwapVammLib for RateSwapVammLib.State;
  using SafeCast for uint256;
  Manager public manager;
  SuperRateSwapVAMMSingleton vamm;

  struct Order {
    bytes32 mktId;
    address userToCredit;
    uint48 next;
    uint48 prev;
    uint256 limitIndexRay;
    uint256 size;
    uint64 orderId;
    uint16 makerFeeBps;
  }

  struct Queue {
    uint256 head;
    Order[] orders;
    uint256 totalSize;
    uint256 tail;
  }

  struct Book {
    uint256 minIndexRay;
    uint256 tickSpacingRay;
    uint256 maturity;
    mapping(uint256 => Queue) long;
    mapping(uint256 => Queue) short;
    uint256 bestBidTick;
    uint256 bestAskTick;
    mapping(uint256 => Location) loc;
    uint256 nextOrderId;
    uint sizeBid;
    uint sizeAsk;
    mapping(uint256 => uint256) askL0;
    uint256 askL1;
    mapping(uint256 => uint256) bidL0;
    uint256 bidL1;
  }

  enum Side {
    Long,
    Short
  }

  struct Location {
    bool exists;
    Side side;
    uint256 tick;
    uint256 index;
  }

  struct FillCtx {
    bytes32 mktId;
    address taker;
    Side takerSide;
    uint256 priceRay;
    RateSwapVammLib.State m;
    uint256 mkrFeeBps;
    uint256 orderId;
    uint256 feeBase;
    bool twapCached;
    Manager.Position pTaker;
    uint256 quoteBudget;
    uint256 quoteMoved;
    uint256 baseMoved;
  }

  function initBook(
    Book storage b,
    uint256 maturityTs,
    uint256 minIndexRay,
    uint256 tickSpacingRay
  ) internal {
    if (tickSpacingRay == 0) revert Errors.InvalidSpacing();
    b.minIndexRay = minIndexRay;
    b.maturity = maturityTs;
    b.tickSpacingRay = tickSpacingRay;
    b.bestAskTick = type(uint256).max;
  }

  function _settleFill(
    FillCtx memory c,
    address maker,
    uint256 tradeSize
  ) internal returns (bool insolventMaker) {
    if (maker == c.taker) revert Errors.CannotFillSelf();

    uint256 spotPrice = c.m.impliedSpot((c.priceRay - 1e27) / 1e9, block.timestamp);

    if (!c.twapCached) {
      vamm.cacheTwap(c.mktId);
      c.twapCached = true;
    }

    Manager.Position memory pTaker = c.pTaker;
    if (pTaker.lastAccrued == 0) {
      pTaker = manager.fetchPosition(c.mktId, c.taker);
      c.pTaker = pTaker;
    }
    Manager.Position memory pMaker = manager.fetchPosition(c.mktId, maker);

    uint256 quoteWei = (tradeSize * 1e18) / spotPrice;
    if (quoteWei * spotPrice < tradeSize * 1e18) quoteWei += 1;
    if (quoteWei > uint256(type(int256).max)) revert Errors.TooMature();
    bool makerIsSolvent;
    if (c.takerSide == Side.Short) {
      makerIsSolvent = _applyShortFill(c, tradeSize, quoteWei, maker, pTaker, pMaker);
    } else {
      makerIsSolvent = _applyLongFill(c, tradeSize, quoteWei, maker, pTaker, pMaker);
    }

    if (!makerIsSolvent) return true;

    emit Fill(c.mktId, maker, c.taker, c.takerSide, tradeSize, c.priceRay);
  }

  function _applyShortFill(
    FillCtx memory c,
    uint256 tradeSize,
    uint256 quoteWei,
    address maker,
    Manager.Position memory pTaker,
    Manager.Position memory pMaker
  ) internal returns (bool makerIsSolvent) {
    uint256 makerFeeB = (tradeSize * c.mkrFeeBps) / 10_000;
    if (pMaker.base < tradeSize + makerFeeB) return false;
    pMaker.base -= tradeSize + makerFeeB;
    pMaker.quote += quoteWei.toInt256();

    makerIsSolvent = manager.writeBookPosition(c.mktId, maker, pMaker, true, c.orderId);

    if (makerIsSolvent) {
      uint256 feeB = (tradeSize * uint256(c.m.feeBps)) / 10_000;
      pTaker.base += tradeSize - feeB;
      pTaker.quote -= quoteWei.toInt256();
      c.feeBase += feeB + makerFeeB;
      c.baseMoved += tradeSize - feeB;
      c.quoteMoved += quoteWei;
    }
  }

  function _applyLongFill(
    FillCtx memory c,
    uint256 tradeSize,
    uint256 quoteWei,
    address maker,
    Manager.Position memory pTaker,
    Manager.Position memory pMaker
  ) internal returns (bool makerIsSolvent) {
    uint256 makerFeeB = (tradeSize * c.mkrFeeBps) / 10_000;
    pMaker.base += tradeSize - makerFeeB;
    pMaker.quote -= quoteWei.toInt256();

    makerIsSolvent = manager.writeBookPosition(c.mktId, maker, pMaker, true, c.orderId);

    if (makerIsSolvent) {
      uint256 feeB = (tradeSize * uint256(c.m.feeBps)) / 10_000;
      pTaker.base -= tradeSize + feeB;
      pTaker.quote += quoteWei.toInt256();
      c.feeBase += feeB + makerFeeB;
      c.baseMoved += tradeSize + feeB;
      c.quoteMoved += quoteWei;
    }
  }

  function _finishWalk(FillCtx memory c) internal {
    if (c.quoteMoved != 0) {
      if (c.takerSide == Side.Short)
        c.pTaker = manager.topUpShortInitialMargin(c.mktId, c.taker, c.pTaker);
      manager.writeBookPosition(c.mktId, c.taker, c.pTaker, false, 0);
    }
    if (c.feeBase > 0) _distributeOrderbookFee(c.mktId, c.feeBase);
  }

  function _budgetCap(
    FillCtx memory c,
    uint256 takerSize,
    uint256 spotPrice
  ) internal pure returns (uint256) {
    if (c.quoteBudget == 0) return takerSize;
    uint256 capBase = ((c.quoteBudget - c.quoteMoved) * spotPrice) / 1e18;
    return takerSize < capBase ? takerSize : capBase;
  }

  function _newFillCtx(
    bytes32 mktId,
    address taker,
    Side takerSide,
    RateSwapVammLib.State memory m
  ) internal pure returns (FillCtx memory c) {
    c.mktId = mktId;
    c.taker = taker;
    c.takerSide = takerSide;
    c.m = m;
  }

  function _matchAtTickLong(
    Book storage b,
    uint256 tick,
    uint256 takerSize,
    FillCtx memory c
  ) internal returns (uint256 filled, uint256 indexRay) {
    Queue storage mq = b.short[tick];
    indexRay = tickToIndex(b, tick);
    c.priceRay = indexRay;

    uint256 spotPrice = c.m.impliedSpot((indexRay - 1e27) / 1e9, block.timestamp);
    if (spotPrice == 0) revert Errors.TooMature();

    uint256 head = mq.head;
    uint256 sizeAsk = b.sizeAsk;

    while (takerSize > 0 && head != 0) {
      if ((takerSize = _budgetCap(c, takerSize, spotPrice)) == 0) break;
      Order storage maker = mq.orders[head - 1];
      {
        uint256 rem = maker.size;
        uint256 tradeBase = (rem * spotPrice) / 1e18;
        if (tradeBase > takerSize) tradeBase = takerSize;
        if (tradeBase == 0) {
          if (maker.userToCredit == c.taker) revert Errors.CannotFillSelf();
          sizeAsk -= rem;
          mq.totalSize -= rem;
          maker.size = 0;
          _onOrderFullyFilled(c.mktId, maker.userToCredit, maker.orderId);
          head = maker.next;
        } else {
          uint256 quoteUsed = (tradeBase * 1e18) / spotPrice;
          if (quoteUsed * spotPrice < tradeBase * 1e18) quoteUsed += 1;
          if (quoteUsed > rem) {
            quoteUsed = rem;
          }

          c.mkrFeeBps = maker.makerFeeBps;
          c.orderId = maker.orderId;
          bool makerInsolvent = _settleFill(c, maker.userToCredit, tradeBase);

          {
            uint256 toDeduct = makerInsolvent ? rem : quoteUsed;
            sizeAsk -= toDeduct;
            mq.totalSize -= toDeduct;
          }
          if (!makerInsolvent) {
            rem = rem - quoteUsed;

            takerSize -= tradeBase;
            filled += tradeBase;
          }

          if ((rem * spotPrice) / 1e18 == 0 || makerInsolvent) {
            if (makerInsolvent)
              emit OrderEjected(
                c.mktId,
                maker.userToCredit,
                Side.Short,
                maker.orderId,
                rem
              );
            if (!makerInsolvent) {
              sizeAsk -= rem;
              mq.totalSize -= rem;
            }
            maker.size = 0;
            _onOrderFullyFilled(c.mktId, maker.userToCredit, maker.orderId);
            head = maker.next;
          } else {
            maker.size = rem;
          }
        }
      }
    }

    mq.head = head;

    if (head == 0) {
      uint256 stranded = mq.totalSize;
      if (stranded > 0) {
        sizeAsk -= stranded;
        mq.totalSize = 0;
      }
      mq.tail = 0;
      b.askL1 = TickBitmap.clear(b.askL0, b.askL1, tick);
      if (b.bestAskTick == tick) {
        b.bestAskTick = sizeAsk == 0
          ? type(uint256).max
          : TickBitmap.nextAtOrAbove(b.askL0, b.askL1, tick + 1);
      }
    }
    b.sizeAsk = sizeAsk;

    if (filled > 0) {
      emit Matched(c.mktId, Side.Short, filled, tick, indexRay);
    }
  }

  function _matchAtTickShort(
    Book storage b,
    uint256 tick,
    uint256 takerSize,
    FillCtx memory c
  ) internal returns (uint256 filled, uint256 indexRay) {
    Queue storage mq = b.long[tick];
    indexRay = tickToIndex(b, tick);
    c.priceRay = indexRay;
    uint256 spotPrice = c.m.impliedSpot((indexRay - 1e27) / 1e9, block.timestamp);
    if (spotPrice == 0) revert Errors.TooMature();

    uint256 head = mq.head;
    uint256 sizeBid = b.sizeBid;

    while (takerSize > 0 && head != 0) {
      if ((takerSize = _budgetCap(c, takerSize, spotPrice)) == 0) break;
      Order storage maker = mq.orders[head - 1];

      uint256 rem = maker.size;
      uint256 tradeBase = rem < takerSize ? rem : takerSize;

      c.mkrFeeBps = maker.makerFeeBps;
      c.orderId = maker.orderId;
      bool makerInsolvent = _settleFill(c, maker.userToCredit, tradeBase);

      uint256 toDeduct = makerInsolvent ? rem : tradeBase;
      sizeBid -= toDeduct;
      mq.totalSize -= toDeduct;
      if (!makerInsolvent) {
        rem = rem - tradeBase;

        takerSize -= tradeBase;
        filled += tradeBase;
      } else {
        emit OrderEjected(c.mktId, maker.userToCredit, Side.Long, maker.orderId, rem);
        rem = 0;
      }

      if (rem == 0) {
        maker.size = 0;
        _onOrderFullyFilled(c.mktId, maker.userToCredit, maker.orderId);
        head = maker.next;
      } else {
        maker.size = rem;
      }
    }

    mq.head = head;

    if (head == 0) {
      uint256 stranded = mq.totalSize;
      if (stranded > 0) {
        sizeBid -= stranded;
        mq.totalSize = 0;
      }
      mq.tail = 0;
      b.bidL1 = TickBitmap.clear(b.bidL0, b.bidL1, tick);
      if (b.bestBidTick == tick) {
        if (sizeBid == 0) {
          b.bestBidTick = 0;
        } else {
          uint256 prev = tick == 0
            ? TickBitmap.NONE
            : TickBitmap.prevAtOrBelow(b.bidL0, b.bidL1, tick - 1);
          b.bestBidTick = prev == TickBitmap.NONE ? 0 : prev;
        }
      }
    }
    b.sizeBid = sizeBid;

    if (filled > 0) {
      emit Matched(c.mktId, Side.Long, filled, tick, indexRay);
    }
  }

  function _onOrderFullyFilled(
    bytes32 mktId,
    address maker,
    uint256 orderId
  ) internal virtual;

  function placeLimit(
    Book storage b,
    Side side,
    bytes32 mktId,
    address user,
    uint256 limitIndexRay,
    uint256 size
  ) internal returns (uint256 orderId, uint256 tick) {
    if (size == 0) revert Errors.SizeEq0();

    uint256 snapped = snapRate(b, side, limitIndexRay);
    if (snapped == 1e27) revert Errors.TickZero();
    tick = indexToTick(b, snapped);
    if (tick > TickBitmap.MAX_TICK) revert Errors.TickAboveMax();

    orderId = ++b.nextOrderId;

    Queue storage q = (side == Side.Long) ? b.long[tick] : b.short[tick];

    if (side == Side.Long) {
      b.sizeBid += size;
    } else {
      b.sizeAsk += size;
    }

    q.orders.push(
      Order({
        mktId: mktId,
        userToCredit: user,
        next: 0,
        prev: uint48(q.tail),
        limitIndexRay: snapped,
        size: size,
        orderId: orderId.toUint64(),
        makerFeeBps: uint16(makerFeeBps(mktId))
      })
    );
    uint256 idx1 = q.orders.length;
    if (q.tail != 0) q.orders[q.tail - 1].next = uint48(idx1);
    else q.head = idx1;
    q.tail = idx1;
    q.totalSize += size;

    b.loc[orderId] = Location({
      exists: true,
      side: side,
      tick: tick,
      index: q.orders.length - 1
    });

    if (side == Side.Long) {
      if (q.totalSize == size) {
        b.bidL1 = TickBitmap.set(b.bidL0, b.bidL1, tick);
        if (tick > b.bestBidTick) b.bestBidTick = tick;
      }
    } else {
      if (q.totalSize == size) {
        b.askL1 = TickBitmap.set(b.askL0, b.askL1, tick);
        if (tick < b.bestAskTick) b.bestAskTick = tick;
      }
    }

    emit OrderPlaced(mktId, user, side, orderId, tick, snapped, size);
  }

  function cancel(
    Book storage b,
    bytes32 mktId,
    uint256 orderId,
    address user
  ) internal returns (uint256 remainingSize) {
    Location memory L = b.loc[orderId];
    if (!L.exists) revert Errors.NotFound();

    Queue storage q = (L.side == Side.Long) ? b.long[L.tick] : b.short[L.tick];
    if (L.index >= q.orders.length) revert Errors.BadIndex();

    Order storage o = q.orders[L.index];
    if (o.userToCredit != user) revert Errors.NotYourOrder();

    remainingSize = o.size;
    if (remainingSize > 0) {
      q.totalSize -= remainingSize;
      o.size = 0;
      if (L.side == Side.Long) b.sizeBid -= remainingSize;
      else b.sizeAsk -= remainingSize;

      uint256 i1 = L.index + 1;
      uint256 p = o.prev;
      uint256 n = o.next;
      if (i1 == q.head) q.head = n;
      else if (p != 0) q.orders[p - 1].next = uint48(n);
      if (i1 == q.tail) q.tail = p;
      else if (n != 0) q.orders[n - 1].prev = uint48(p);
    }

    if (q.totalSize == 0) {
      q.head = 0;
      q.tail = 0;
      if (L.side == Side.Long) {
        b.bidL1 = TickBitmap.clear(b.bidL0, b.bidL1, L.tick);
        if (b.bestBidTick == L.tick) {
          uint256 prev = L.tick == 0
            ? TickBitmap.NONE
            : TickBitmap.prevAtOrBelow(b.bidL0, b.bidL1, L.tick - 1);
          b.bestBidTick = prev == TickBitmap.NONE ? 0 : prev;
        }
      } else {
        b.askL1 = TickBitmap.clear(b.askL0, b.askL1, L.tick);
        if (b.bestAskTick == L.tick) {
          b.bestAskTick = TickBitmap.nextAtOrAbove(b.askL0, b.askL1, L.tick + 1);
        }
      }
    }

    delete b.loc[orderId];
    emit OrderCancelled(mktId, o.userToCredit, L.side, orderId, L.tick, remainingSize);
  }

  function bestBid(Book storage b) internal view returns (uint256 indexRay) {
    if (b.bestBidTick == 0) return 0;
    return tickToIndex(b, b.bestBidTick);
  }

  function bestAsk(Book storage b) internal view returns (uint256 indexRay) {
    if (b.bestAskTick == type(uint256).max) return 0;
    return tickToIndex(b, b.bestAskTick);
  }

  function depthAtTick(
    Book storage b,
    Side side,
    uint256 tick
  ) internal view returns (uint256) {
    return (side == Side.Long) ? b.long[tick].totalSize : b.short[tick].totalSize;
  }

  function indexToTick(Book storage b, uint256 indexRay) internal view returns (uint256) {
    return IndexTicksRay.indexToTick(indexRay, b.minIndexRay, b.tickSpacingRay);
  }

  function tickToIndex(Book storage b, uint256 tick) internal view returns (uint256) {
    return IndexTicksRay.tickToIndex(tick, b.minIndexRay, b.tickSpacingRay);
  }

  function snapRate(
    Book storage b,
    Side side,
    uint256 rawIndexRay
  ) internal view returns (uint256) {
    return
      IndexTicksRay.snapToTick(
        rawIndexRay,
        b.minIndexRay,
        b.tickSpacingRay,
        side == Side.Short
      );
  }

  function makerFeeBps(bytes32 mktId) public view virtual returns (uint256);

  function _distributeOrderbookFee(bytes32 mktId, uint256 feeBase) internal {
    (, uint256 shareWad) = manager.swapFeeConfig();
    uint256 pBase = shareWad > 0 ? (feeBase * shareWad) / 1e18 : 0;
    if (pBase > 0) manager.accrueProtocolFee(mktId, true, pBase);
    uint256 vaultFeeB = feeBase - pBase;
    if (vaultFeeB > 0) manager.accrueFeesBaseToVault(mktId, vaultFeeB);
    emit VaultOrderbookFeeAccrued(mktId, vaultFeeB.toInt256());
  }

  event OrderPlaced(
    bytes32 indexed mktId,
    address indexed user,
    Side side,
    uint256 orderId,
    uint256 tick,
    uint256 limitIndexRay,
    uint256 size
  );

  event OrderCancelled(
    bytes32 mktId,
    address indexed user,
    Side side,
    uint256 orderId,
    uint256 tick,
    uint256 remainingSize
  );

  event Matched(
    bytes32 indexed mktId,
    Side makerSide,
    uint256 takerSize,
    uint256 tick,
    uint256 indexRay
  );

  event Fill(
    bytes32 indexed mktId,
    address indexed maker,
    address indexed taker,
    Side takerSide,
    uint256 size,
    uint256 priceRay
  );

  event VaultOrderbookFeeAccrued(bytes32 indexed mktId, int256 amt);

  event OrderEjected(
    bytes32 indexed mktId,
    address indexed maker,
    Side side,
    uint256 orderId,
    uint256 remainingSize
  );
}
