// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Errors } from "src/libraries/Errors.sol";

library RateSwapVammLib {
  struct State {
    string tokenBase;
    string tokenQuote;
    uint256 base;
    uint256 quote;
    uint256 k;
    uint16 feeBps;
    uint256 maturity;
    uint256 start;
    uint256 startIndexRay;
    uint256 lastDecay;
  }

  function init(
    uint256 base,
    uint256 quote,
    uint16 feeBps,
    string memory tokenQuote,
    string memory tokenBase,
    uint256 maturity,
    uint256 startIndexRay,
    uint256 start
  ) internal pure returns (State memory s) {
    if (base == 0 || quote == 0) revert Errors.BadReserves();
    uint256 epochs = (maturity - start) / 12;
    if ((base * 1e18) / quote < epochs * (epochs + 1) || base < epochs * epochs)
      revert Errors.BadReserves();
    s = State({
      tokenBase: tokenBase,
      tokenQuote: tokenQuote,
      base: base,
      quote: quote,
      k: base * quote,
      feeBps: feeBps,
      maturity: maturity,
      start: start,
      startIndexRay: startIndexRay,
      lastDecay: start
    });
  }

  function price(State memory s) internal pure returns (uint256) {
    return (((s.base) * 1e18) / s.quote);
  }

  function swapBaseIn(
    State memory s,
    uint256 baseIn
  ) internal pure returns (uint256 quoteOut, uint256 fee) {
    if (!(baseIn > 0)) revert Errors.ZeroIn();
    fee = (baseIn * s.feeBps) / (10_000 + s.feeBps);
    uint256 newBase = s.base + baseIn - fee;
    uint256 newQuote = s.k / newBase;
    quoteOut = s.quote - newQuote;
    s.base = newBase;
    s.quote = newQuote;
  }

  function swapQuoteIn(
    State memory s,
    uint256 quoteIn
  ) internal pure returns (uint256 baseOut, uint256 fee) {
    if (!(quoteIn > 0)) revert Errors.ZeroIn();
    uint256 newQuote = s.quote + quoteIn;
    uint256 newBase = s.k / newQuote;
    uint256 rawOut = s.base - newBase;
    fee = (rawOut * s.feeBps) / 10_000;
    baseOut = rawOut - fee;
    s.quote = newQuote;
    s.base = s.base - rawOut;
  }

  function solveBaseInForQuoteOut(
    State memory s,
    bool hasFee,
    uint256 quoteOutTarget
  ) internal pure returns (uint256 baseIn) {
    if (quoteOutTarget == 0) revert Errors.ZeroOut();
    if (!(quoteOutTarget < s.quote)) revert Errors.InsufficientLiquidity();
    uint256 newBase = s.k / (s.quote - quoteOutTarget);
    if (newBase * (s.quote - quoteOutTarget) < s.k) newBase += 1;
    if (!(newBase > s.base)) revert Errors.InvalidSolution();
    baseIn = newBase - s.base;
    if (hasFee) {
      uint256 gross = (baseIn * (10_000 + s.feeBps) + 9_999) / 10_000;
      uint256 lower = gross - 1;
      if (lower - (lower * s.feeBps) / (10_000 + s.feeBps) >= baseIn) gross = lower;
      baseIn = gross;
    }
  }

  function decayPrice(State memory s, uint256 p) internal view returns (uint256) {
    uint256 elapsed = block.timestamp - s.start;
    elapsed = (elapsed / 12) * 12;
    uint256 qNow = s.start + elapsed;

    if (qNow <= s.lastDecay) return p;
    uint256 elapsedWad = ((qNow - s.lastDecay) * 1e18) / (s.maturity - s.lastDecay);
    if (elapsedWad >= 1e18) return 0;
    return (p * (1e18 - elapsedWad)) / 1e18;
  }

  function decayFixed(
    State memory s,
    uint256 spotPrice
  ) internal view returns (State memory) {
    uint256 elapsed = block.timestamp - s.start;
    elapsed = (elapsed / 12) * 12;
    uint256 qNow = s.start + elapsed;

    if (qNow == s.lastDecay) return s;
    uint256 elapsedWad = ((qNow - s.lastDecay) * 1e18) / (s.maturity - s.lastDecay);
    if (elapsedWad < 1e18) {
      uint256 expPrice = (spotPrice * (1e18 - elapsedWad)) / 1e18;
      uint256 old_k = s.base * s.quote;
      uint256 new_k = (old_k * expPrice) / 1e18;
      uint256 newBase = sqrt(new_k);
      if (newBase == 0) {
        s.lastDecay = qNow;
        return s;
      }
      s.base = newBase;
      s.quote = old_k / newBase;
      s.k = s.base * s.quote;
      s.lastDecay = qNow;
    } else {
      s.base = 0;
    }
    return s;
  }

  function impliedAPR(State memory s, uint256 spotPrice) internal view returns (uint256) {
    if (block.timestamp >= s.maturity) {
      return 0;
    }
    uint256 elapsed = block.timestamp - s.start;

    elapsed = (elapsed / 12) * 12;
    uint256 remaining = s.maturity - s.start - elapsed;
    if (remaining == 0) {
      return 0;
    }
    uint256 startWad = _scaleRayToNotional(s.startIndexRay);
    uint256 pctGainWad = (spotPrice * 1e18) / startWad;
    uint256 aprScaled = (pctGainWad * 365 days) / remaining;
    return aprScaled;
  }

  function impliedSpot(
    State memory s,
    uint256 aprScaled,
    uint256 block_timestamp
  ) internal pure returns (uint256) {
    uint256 elapsed = block_timestamp - s.start;
    elapsed = (elapsed / 12) * 12;
    uint256 qNow = s.start + elapsed;

    if (qNow >= s.maturity) {
      return 0;
    }
    uint256 remaining = s.maturity - qNow;

    uint256 pctGainWad = (aprScaled * remaining) / 365 days;

    uint256 startWad = _scaleRayToNotional(s.startIndexRay);
    if (startWad == 0) return 0;
    uint256 expPrice = (pctGainWad * startWad) / 1e18;
    return expPrice;
  }

  function sqrt(uint256 x) internal pure returns (uint256) {
    if (x == 0) return 0;
    uint256 xx = x;
    uint256 r = 1;
    if (xx >= 0x100000000000000000000000000000000) {
      xx >>= 128;
      r <<= 64;
    }
    if (xx >= 0x10000000000000000) {
      xx >>= 64;
      r <<= 32;
    }
    if (xx >= 0x100000000) {
      xx >>= 32;
      r <<= 16;
    }
    if (xx >= 0x10000) {
      xx >>= 16;
      r <<= 8;
    }
    if (xx >= 0x100) {
      xx >>= 8;
      r <<= 4;
    }
    if (xx >= 0x10) {
      xx >>= 4;
      r <<= 2;
    }
    if (xx >= 0x8) {
      r <<= 1;
    }
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    r = (r + x / r) >> 1;
    uint256 r1 = x / r;
    return (r < r1 ? r : r1);
  }

  function _scaleRayToNotional(uint256 ray) internal pure returns (uint256 notional) {
    return ray / 1e9;
  }
}
