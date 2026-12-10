// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

library TickBitmap {
  uint256 internal constant MAX_TICK = 65_535;

  uint256 internal constant NONE = type(uint256).max;

  function set(
    mapping(uint256 => uint256) storage l0,
    uint256 l1,
    uint256 tick
  ) internal returns (uint256) {
    uint256 w = tick >> 8;
    l0[w] |= (1 << (tick & 0xff));
    return l1 | (1 << w);
  }

  function clear(
    mapping(uint256 => uint256) storage l0,
    uint256 l1,
    uint256 tick
  ) internal returns (uint256) {
    uint256 w = tick >> 8;
    uint256 word = l0[w] & ~(uint256(1) << (tick & 0xff));
    l0[w] = word;
    if (word == 0) l1 &= ~(uint256(1) << w);
    return l1;
  }

  function nextAtOrAbove(
    mapping(uint256 => uint256) storage l0,
    uint256 l1,
    uint256 fromTick
  ) internal view returns (uint256) {
    if (fromTick > MAX_TICK) return NONE;
    uint256 w = fromTick >> 8;
    uint256 word = l0[w] & ~((uint256(1) << (fromTick & 0xff)) - 1);
    if (word != 0) return (w << 8) | lsb(word);
    if (w == 255) return NONE;
    word = l1 & ~((uint256(1) << (w + 1)) - 1);
    if (word == 0) return NONE;
    w = lsb(word);
    return (w << 8) | lsb(l0[w]);
  }

  function prevAtOrBelow(
    mapping(uint256 => uint256) storage l0,
    uint256 l1,
    uint256 fromTick
  ) internal view returns (uint256) {
    if (fromTick > MAX_TICK) fromTick = MAX_TICK;
    uint256 w = fromTick >> 8;
    uint256 bit = fromTick & 0xff;
    uint256 word = l0[w] &
      (bit == 255 ? type(uint256).max : (uint256(1) << (bit + 1)) - 1);
    if (word != 0) return (w << 8) | msb(word);
    if (w == 0) return NONE;
    word = l1 & ((uint256(1) << w) - 1);
    if (word == 0) return NONE;
    w = msb(word);
    return (w << 8) | msb(l0[w]);
  }

  function lsb(uint256 x) internal pure returns (uint256) {
    unchecked {
      return msb(x & (~x + 1));
    }
  }

  function msb(uint256 x) internal pure returns (uint256 r) {
    unchecked {
      if (x >= 1 << 128) {
        x >>= 128;
        r += 128;
      }
      if (x >= 1 << 64) {
        x >>= 64;
        r += 64;
      }
      if (x >= 1 << 32) {
        x >>= 32;
        r += 32;
      }
      if (x >= 1 << 16) {
        x >>= 16;
        r += 16;
      }
      if (x >= 1 << 8) {
        x >>= 8;
        r += 8;
      }
      if (x >= 1 << 4) {
        x >>= 4;
        r += 4;
      }
      if (x >= 1 << 2) {
        x >>= 2;
        r += 2;
      }
      if (x >= 2) {
        r += 1;
      }
    }
  }
}
