// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

library Errors {
  error AlreadyInitialized();
  error SignatureExpired();
  error InvalidSignature();
  error FeeTooHigh();
  error MarketMatured();
  error InvalidParam();
  error SolvencyCheckFailed();
  error CollateralNotAllowed();
  error InvalidTimestamps();
  error NeedsAuth();
  error MktExpired();
  error OnlyManager();
  error ViolatesTwapDivergenceBound();
  error ZeroOut();
  error ZeroIn();
  error VaultExceedsRiskParams();
  error InvalidSpacing();
  error LiquidationSlippageExceeded();

  error NotUnderwater();
  error NotEnabled();
  error CreationEpochMustBeL1Head();
  error CannotForecloseSelf();
  error NoEquityForPartialForeclose();
  error InvalidLiquidationParams();
  error InvalidProtocolFeeShare();
  error InvalidOrderBookGranularity();
  error InvalidSafeLtvNumerator();
  error InvalidMarketLtv();
  error BadDebtExceedsHeadroom();
  error StartNotEpochAligned();
  error InsufficientBookDepth();

  error PermitCallFailed();
  error NotPermit();
  error MalformedPermit();
  error PermitMismatch();
  error OnlyRelayer();
  error InvalidSignatureLength();
  error InsufficientGas();
  error BadStateTransition();
  error ScaleImmutable();
  error DepositBelowGasReserve(uint256 topUp);
  error ZeroAddress();

  error InvalidCaller();
  error TooLittleOut();
  error BatchCallFailed();
  error HasOpenOrders();
  error InvalidOption();
  error OracleNotRegistered();
  error VammDisabledInMatchedMode();
  error InvalidWindow();
  error ViolatesOpenInterestCap();

  error CannotCrossBook();
  error NoAsks();
  error NoBids();
  error PriceLtMin();
  error PriceGtMax();
  error SizeTooSmall();
  error TooManyOrders();

  error SizeEq0();
  error NotFound();
  error BadIndex();
  error NotYourOrder();
  error TooMature();
  error CannotFillSelf();
  error TickZero();
  error TickAboveMax();

  error NotEnoughOut();
  error InvalidFee();
  error ExistingMarket();
  error ZeroCloseAmount();

  error InvalidSolution();
  error InsufficientLiquidity();
  error BadReserves();

  error OnlyVamm();
  error SubscriptionClosed();
  error VaultPayoutExceedsHeadroom();
  error VaultCapExceeded();
  error VaultInsolvent();
  error InvalidExposure();
  error MaturityNotEpochAligned();
  error InvalidOiCapGrowthCeiling();
  error VaultDisabledInMatchedMode();
  error WriteOffNotEligible();
  error MinSharesNotMet();
  error VaultSupplyBelowFloor();

  error StaleForwardRate();
  error FutureTimestamp();
  error AttestationRequired();
  error ZeroTimestamp();
  error InsufficientAttestations();
  error InvalidAttester();
  error UnsortedAttesters();
  error InvalidForwardRate();

  error NoData();
  error NegRange();
  error NonMonotonicIndex();
  error ExcessiveIndexGrowth();

  error RateLtMin();

  error NotMinter();
}
