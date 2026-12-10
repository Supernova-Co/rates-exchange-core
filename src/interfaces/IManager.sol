// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.4;

interface IManager {
  type FeeType is uint8;
  type ManagerParam is uint8;
  type LiquidationPath is uint8;

  struct Position {
    uint256 base;
    uint256 poolDebtAccWad;
    int256 quote;
    uint256 lastAccrued;
    uint256 baseLockedForOrders;
    uint256 quoteLockedForOrders;
  }

  error AccessControlBadConfirmation();
  error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);
  error AlreadyInitialized();
  error CannotForecloseSelf();
  error CollateralNotAllowed();
  error CreationEpochMustBeL1Head();
  error InvalidLiquidationParams();
  error InvalidOrderBookGranularity();
  error InvalidParam();
  error InvalidProtocolFeeShare();
  error NotEnabled();
  error NotUnderwater();
  error SolvencyCheckFailed();

  event ClearingHouseSet(address oldClearingHouse, address newClearingHouse);
  event DepositedToMarket(bytes32 indexed mktId, address indexed user, uint256 amount);
  event ParamSet(
    ManagerParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );
  event InterestSettledForPosition(
    bytes32 indexed mktId,
    address indexed user,
    int256 exposureQuote,
    uint256 baseInMarket,
    int256 deltaBase,
    uint256 lastAccrued
  );
  event OrderbookSet(address oldOrderbook, address newOrderbook);
  event PositionLiquidated(
    bytes32 indexed market,
    address indexed userLiquidated,
    address liquidator,
    uint256 amountClosed,
    uint256 premium
  );
  event ProtocolFeeAccrued(
    bytes32 indexed mktId,
    FeeType feeType,
    int256 quoteFee,
    uint256 baseFee
  );
  event ProtocolFeeConfigSet(FeeType feeType, address recipient, uint256 shareWad);
  event RoleAdminChanged(
    bytes32 indexed role,
    bytes32 indexed previousAdminRole,
    bytes32 indexed newAdminRole
  );
  event RoleGranted(
    bytes32 indexed role,
    address indexed account,
    address indexed sender
  );
  event RoleRevoked(
    bytes32 indexed role,
    address indexed account,
    address indexed sender
  );
  event UserForeclosed(
    bytes32 indexed market,
    address indexed userLiquidated,
    address liquidator,
    Position positionTaken
  );
  event VammSet(address oldVamm, address newVamm);
  event VaultSet(address oldVault, address newVault);
  event WithdrawnFromMarket(bytes32 indexed mktId, address indexed user, uint256 amount);

  function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
  function LIQUIDATOR_ROLE() external view returns (bytes32);
  function MARKET_ROLE() external view returns (bytes32);
  function ROUTER_ROLE() external view returns (bytes32);
  function accrueFeesBaseToVault(bytes32 mktId, uint256 feesBase) external;
  function accrueProtocolFee(bytes32 mktId, bool isSwap, uint256 baseFee) external;
  function accrueToCollateral(
    bytes32 mktId,
    address user
  ) external returns (int256 claimWad);
  function book() external view returns (address);
  function checkSolvent(
    bytes32 mktId,
    Position memory p,
    bool isSafeCheck
  ) external view returns (bool);
  function clearOrderLock(bytes32 mktId, address user, uint256 orderId) external;
  function clearingHouse() external view returns (address);
  function debitBaseMarket(
    bytes32 mkt,
    address user,
    uint256 amount
  ) external returns (Position memory p);
  function debitQuoteMarket(
    bytes32 mkt,
    address user,
    uint256 amount,
    uint256 limitApr
  ) external returns (uint256 defaultMargin, uint256 quoteLocked);
  function defaultMarketLtv() external view returns (uint256);
  function depositToMarket(bytes32 mktId, address user, uint256 amountBase) external;
  function topUpShortInitialMargin(
    bytes32 mkt,
    address user,
    Position memory p
  ) external returns (Position memory);
  function fetchPosition(
    bytes32 mktId,
    address user
  ) external returns (Position memory p);
  function foreclosureFeeConfig()
    external
    view
    returns (address recipient, uint256 shareWad);
  function getLiquidationAPR(bytes32 mktId, address user) external view returns (uint256);
  function getMaintenanceMargin(
    bytes32 mktId,
    address user
  ) external view returns (uint256);
  function getPosition(
    bytes32 mktId,
    address user,
    bool previewAccrued
  ) external view returns (Position memory p);
  function getRoleAdmin(bytes32 role) external view returns (bytes32);
  function globalOracle() external view returns (address);
  function grantRole(bytes32 role, address account) external;
  function hasRole(bytes32 role, address account) external view returns (bool);
  function initMarket(
    bytes32 _mktId,
    address _collateral,
    address _underlying,
    uint256 _startTs,
    uint256 _maturity
  ) external returns (uint256 startRayIndex);
  function initialize(address _guardian, address _oracle) external;
  function isForeclosureAllowed() external view returns (bool);
  function isInitialized() external view returns (bool);
  function liquidate(
    LiquidationPath _path,
    bytes32 _mktId,
    address _user,
    uint256 _percent1e18,
    uint256 _capitalInfusion
  ) external returns (uint256 badDebtWad);
  function liquidationPenaltyE5() external view returns (uint256);
  function liquidationVaultShareE5() external view returns (uint256);
  function liquidatorShareE5() external view returns (uint256);
  function marketToGlobalState(
    bytes32 mktId
  )
    external
    view
    returns (
      address underlying,
      uint256 startRay,
      uint256 maturityTs,
      address collateral
    );
  function mktIdToLtv(bytes32) external view returns (uint256);
  function orderBookGranularity() external view returns (uint256);
  function positions(
    bytes32,
    address
  )
    external
    view
    returns (
      uint256 base,
      uint256 poolDebtAccWad,
      int256 quote,
      uint256 lastAccrued,
      uint256 baseLockedForOrders,
      uint256 quoteLockedForOrders
    );
  function quoteInitialMargin(
    bytes32 mkt,
    uint256 amount,
    uint256 limitApr
  ) external view returns (uint256);
  function recordOrderLock(
    bytes32 mktId,
    address user,
    uint256 orderId,
    uint256 baseAmt,
    uint256 quoteAmt
  ) external;
  function renounceRole(bytes32 role, address callerConfirmation) external;
  function revokeRole(bytes32 role, address account) external;
  function setBook(address _book) external;
  function setClearingHouse(address _house) external;
  function setParam(ManagerParam _param, bytes32 _mktId, uint256 _value) external;
  function setProtocolFeeConfig(
    FeeType _feeType,
    address _recipient,
    uint256 _share
  ) external;
  function setVault(address _vault) external;
  function setVirtualAmm(address _vamm) external;
  function settlementFeeConfig()
    external
    view
    returns (address recipient, uint256 shareWad);
  function supportsInterface(bytes4 interfaceId) external view returns (bool);
  function swapFeeConfig() external view returns (address recipient, uint256 shareWad);
  function syncFunding(bytes32 mktId) external;
  function vamm() external view returns (address);
  function vault() external view returns (address);
  function version() external pure returns (uint256 major, uint256 minor, uint256 patch);
  function withdrawFromMarket(bytes32 mktId, address user, uint256 amountBase) external;
  function writeBookPosition(
    bytes32 mktId,
    address user,
    Position memory p,
    bool check,
    uint256 orderId
  ) external returns (bool written);
  function writeVammPosition(
    bytes32 mktId,
    address user,
    Position memory p,
    int256 baseConsumed
  ) external;
}
