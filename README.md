![Logo](assets/logo.png)

# Rates Exchange: SuperRateSwap protocol

### Overview

SuperRateSwap is an on-chain derivatives protocol that enables users to take fixed or floating exposure on yield-bearing debt instruments. The system creates markets that reference the growth of an underlying borrow index over a fixed maturity window, allowing traders to hedge or speculate on future borrowing costs, forward rates, or yield volatility.

By transforming index growth into a standardized settlement value, SuperRateSwap provides a transparent and composable way for expressing views on interest-rate movements.

### High level Contract Architecture

![diagram](assets/Highlevel-architecture.png)

### [Router](src/RateSwapRouter.sol)

User-facing entry point for trading, deposits and withdrawals. Coordinates execution across the vAMM and the OrderBook and verifies signed user intents.

### [Virtual AMM](src/vAMM/vAMMSingleton.sol)

Continuous pricing engine for fixed-vs-floating exposure, with time-decay toward maturity and TWAP tracking. Supporting math lives in [RateSwapVammLib](src/vAMM/RateSwapVammLib.sol).

### [OrderBook](src/OrderBook/OrderBook.sol)

On-chain limit order book with deterministic price-time matching and atomic settlement (see [OrderBookBase](src/OrderBook/OrderBookBase.sol) and [TickBitmap](src/OrderBook/TickBitmap.sol)).

### [Manager](src/Manager.sol)

Central orchestrator for market state: position lifecycle, funding accrual, margin and solvency enforcement, and liquidations.

### [Vault](src/vAMM/Vault.sol)

LP-funded counterparty to vAMM trades. Settles funding, tracks exposure and enforces risk limits.

### [ClearingHouse](src/ClearingHouse.sol)

Custody contract for whitelisted collateral and internal credit accounting.

### [Oracle — Accumulator](src/oracle/Accumulator.sol)

Epoch-based accumulator for the underlying borrow index, read by the Manager for funding accrual. Index math lives in [AccumulatorLib](src/oracle/AccumulatorLib.sol).

All core contracts are deployed behind EIP-1967 transparent proxies ([SupernovaTransparentProxy](src/SupernovaTransparentProxy.sol)).

---

### Audits

Security reviews by [Zenith](https://zenith.security). Each report covers the commits listed in its scope section. Those are earlier versions of these contracts; the fixes for resolved findings are included here.

- [Supernova (Jan 2026)](audits/2026-02-zenith-supernova.pdf)
- [Rates Exchange (Sept 2026)](audits/2026-10-zenith-rates-exchange-v2.pdf)
- [Supernova (Nov 2026)](audits/2026-12-zenith-supernova.pdf)

# Usage and setup

### 1) Install dependencies

```
npm install
```

### 2) Compile

```
forge build
```
