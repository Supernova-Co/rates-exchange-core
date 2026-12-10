// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { OrderBook } from "src/OrderBook/OrderBook.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";

library RouteSolverLib {
  using RateSwapVammLib for RateSwapVammLib.State;

  function solveRouteSell(
    OrderBook book,
    SuperRateSwapVAMMSingleton vamm,
    bytes32 mktId,
    uint256 quoteToSell,
    uint256 maxSteps
  ) external view returns (uint256 bookQuote, uint256 minRateRay, uint256 bookBaseEst) {
    RateSwapVammLib.State memory m = vamm.marketsStruct(mktId);
    m = m.decayFixed(m.price());

    uint256 tick;
    {
      (uint256 bestTick, , uint256 bestDepth) = book.depthAtBestBid(mktId);
      if (bestDepth == 0) return (0, 0, 0);
      tick = bestTick;
    }

    uint256 bidLeft = book.getSizeBid(mktId);

    uint256 rateRay;
    uint256 tickSpacingRay;
    {
      uint256 floorRateRay;
      (floorRateRay, tickSpacingRay) = book.bookConfig(mktId);
      rateRay = floorRateRay + tick * tickSpacingRay;
    }

    for (; maxSteps > 0 && quoteToSell > 0; ) {
      uint256 take = book.depthAtTick(mktId, true, tick);
      {
        uint256 bookPrice;
        if (rateRay > 1e27)
          bookPrice = m.impliedSpot((rateRay - 1e27) / 1e9, block.timestamp);
        if (bookPrice == 0) break;

        uint256 vammCap;
        {
          uint256 quoteStar = RateSwapVammLib.sqrt((m.k / bookPrice) * 1e18);
          if (quoteStar > m.quote) vammCap = quoteStar - m.quote;
        }

        if (vammCap >= quoteToSell) break;

        if (take != 0) {
          bidLeft -= take > bidLeft ? bidLeft : take;
          take = (take * 1e18 + bookPrice - 1) / bookPrice;
          if (take > quoteToSell - vammCap) take = quoteToSell - vammCap;
          bookQuote += take;
          quoteToSell -= take;
          minRateRay = rateRay;
          bookBaseEst +=
            (take * bookPrice * (10_000 - uint256(m.feeBps))) /
            (10_000 * 1e18);
          if (bidLeft == 0) break;
        }
      }

      if (tick == 0) break;
      take = _prevBid(book, mktId, tick - 1);
      if (take == type(uint256).max) break;
      unchecked {
        --maxSteps;
        rateRay -= (tick - take) * tickSpacingRay;
        tick = take;
      }
    }
  }

  function solveRouteBuy(
    OrderBook book,
    SuperRateSwapVAMMSingleton vamm,
    bytes32 mktId,
    uint256 quoteToBuy,
    uint256 maxSteps
  ) external view returns (uint256 bookQuote, uint256 maxRateRay, uint256 bookBaseEst) {
    RateSwapVammLib.State memory m = vamm.marketsStruct(mktId);
    m = m.decayFixed(m.price());

    uint256 tick;
    {
      (uint256 bestTick, , uint256 bestDepth) = book.depthAtBestAsk(mktId);
      if (bestDepth == 0) return (0, 0, 0);
      tick = bestTick;
    }

    uint256 askLeft = book.getSizeAsk(mktId);

    uint256 rateRay;
    uint256 tickSpacingRay;
    {
      uint256 minRateRay;
      (minRateRay, tickSpacingRay) = book.bookConfig(mktId);
      rateRay = minRateRay + tick * tickSpacingRay;
    }

    for (; maxSteps > 0 && quoteToBuy > 0; ) {
      uint256 take = book.depthAtTick(mktId, false, tick);
      {
        uint256 bookPrice;
        if (rateRay > 1e27)
          bookPrice = m.impliedSpot((rateRay - 1e27) / 1e9, block.timestamp);

        if (bookPrice == 0) break;

        uint256 vammNet;
        {
          uint256 quoteStar = RateSwapVammLib.sqrt((m.k / bookPrice) * 1e18);
          if (quoteStar < m.quote) vammNet = m.quote - quoteStar;
        }

        if (vammNet >= quoteToBuy) break;

        if (take != 0) {
          askLeft -= take > askLeft ? askLeft : take;
          if (take > quoteToBuy - vammNet) take = quoteToBuy - vammNet;
          bookQuote += take;
          quoteToBuy -= take;
          maxRateRay = rateRay;
          bookBaseEst += _withFee((take * bookPrice) / 1e18, m.feeBps) + 1;
          if (askLeft == 0) break;
        }
      }

      take = _nextAsk(book, mktId, tick + 1);
      if (take == type(uint256).max) break;
      unchecked {
        --maxSteps;
        rateRay += (take - tick) * tickSpacingRay;
        tick = take;
      }
    }
  }

  function solveRouteBuyBase(
    OrderBook book,
    SuperRateSwapVAMMSingleton vamm,
    bytes32 mktId,
    uint256 baseToSpend,
    uint256 maxSteps
  ) external view returns (uint256 bookBase, uint256 maxRateRay) {
    RateSwapVammLib.State memory m = vamm.marketsStruct(mktId);
    m = m.decayFixed(m.price());

    uint256 tick;
    {
      (uint256 bestTick, , uint256 bestDepth) = book.depthAtBestAsk(mktId);
      if (bestDepth == 0) return (0, 0);
      tick = bestTick;
    }

    uint256 askLeft = book.getSizeAsk(mktId);

    uint256 rateRay;
    uint256 tickSpacingRay;
    {
      uint256 minRateRay;
      (minRateRay, tickSpacingRay) = book.bookConfig(mktId);
      rateRay = minRateRay + tick * tickSpacingRay;
    }

    for (; maxSteps > 0 && baseToSpend > 0; ) {
      uint256 take = book.depthAtTick(mktId, false, tick);
      {
        uint256 bookPrice;
        if (rateRay > 1e27)
          bookPrice = m.impliedSpot((rateRay - 1e27) / 1e9, block.timestamp);

        if (bookPrice == 0) break;

        uint256 vammCap;
        {
          uint256 baseStar = RateSwapVammLib.sqrt((m.k / 1e18) * bookPrice);
          if (baseStar > m.base) vammCap = _withFee(baseStar - m.base, m.feeBps);
        }

        if (vammCap >= baseToSpend) break;

        if (take != 0) {
          askLeft -= take > askLeft ? askLeft : take;
          take = _withFee((take * bookPrice) / 1e18, m.feeBps);
          if (take > baseToSpend - vammCap) take = baseToSpend - vammCap;
          bookBase += take;
          baseToSpend -= take;
          maxRateRay = rateRay;
          if (askLeft == 0) break;
        }
      }

      take = _nextAsk(book, mktId, tick + 1);
      if (take == type(uint256).max) break;
      unchecked {
        --maxSteps;
        rateRay += (take - tick) * tickSpacingRay;
        tick = take;
      }
    }
  }

  function _nextAsk(
    OrderBook book,
    bytes32 mktId,
    uint256 from
  ) private view returns (uint256) {
    return book.nextPopulatedAskTick(mktId, from);
  }

  function _prevBid(
    OrderBook book,
    bytes32 mktId,
    uint256 from
  ) private view returns (uint256) {
    return book.prevPopulatedBidTick(mktId, from);
  }

  function _withFee(uint256 fill, uint256 feeBps) private pure returns (uint256) {
    return (fill * (10_000 + feeBps) + 9_999) / 10_000;
  }
}
