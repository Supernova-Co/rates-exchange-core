// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.4;

library Manager {
  struct Position {
    uint256 base;
    uint256 poolDebtAccWad;
    int256 quote;
    uint256 lastAccrued;
    uint256 baseLockedForOrders;
    uint256 quoteLockedForOrders;
  }
}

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
}

interface IVAMM {
  type VammParam is uint8;

  error AccessControlBadConfirmation();
  error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);
  error AlreadyInitialized();
  error BadReserves();
  error ExistingMarket();
  error InsufficientLiquidity();
  error InvalidFee();
  error InvalidParam();
  error InvalidSolution();
  error InvalidTimestamps();
  error MktExpired();
  error NotEnoughOut();
  error OnlyManager();
  error SafeCastOverflowedUintToInt(uint256 value);
  error ZeroCloseAmount();
  error ZeroIn();
  error ZeroOut();

  event MarketCreated(bytes32 indexed mktId, RateSwapVammLib.State s);
  event ParamSet(
    VammParam indexed param,
    bytes32 indexed mktId,
    uint256 oldValue,
    uint256 newValue
  );
  event PositionClosed(bytes32 indexed marketId, address indexed user);
  event PositionPartiallyClosed(
    bytes32 indexed marketId,
    address indexed user,
    uint256 amountIn
  );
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
  event SwapExecuted(
    bytes32 indexed marketId,
    address indexed user,
    bool indexed isBuy,
    uint256 amountIn,
    uint256 amountOut
  );

  function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
  function DEFAULT_MIN_PRICE_WINDOW() external view returns (uint256);
  function DEPLOYER_ROLE() external view returns (bytes32);
  function GLOBAL_FEE_ROLE() external view returns (bytes32);
  function MAX_PRICE_WINDOW() external view returns (uint256);
  function MIN_PRICE_WINDOW() external view returns (uint256);
  function ROUTER_ROLE() external view returns (bytes32);
  function cacheTwap(bytes32 mktId) external;
  function clearingHouse() external view returns (address);
  function closeLiquidation(
    bytes32 mktId,
    address user,
    Manager.Position memory p,
    uint256 percent1e18
  ) external returns (uint256, uint256);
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
  ) external returns (bytes32 key);
  function defaultMaxTwapDivergenceAprWad() external view returns (uint256);
  function defaultMinPriceWindow() external view returns (uint256);
  function getAprFromArbitraryPrice(
    bytes32 mktId,
    uint256 priceQuote
  ) external view returns (uint256);
  function getSpotFromAPR(
    bytes32 mktId,
    uint256 apr1e18,
    uint256 timestamp
  ) external view returns (uint256);
  function getFee(bytes32 mktId) external view returns (uint256 feeBps);
  function getMaturity(bytes32 mktId) external view returns (uint256);
  function getPrice(bytes32 mktId) external view returns (uint256);
  function getReserves(bytes32 mktId) external view returns (uint256 q, uint256 b);
  function getRoleAdmin(bytes32 role) external view returns (bytes32);
  function getTimeWeightedPricePerMarketCurrent(
    bytes32 mktId
  ) external view returns (uint256 weightedPrice);
  function grantRole(bytes32 role, address account) external;
  function hasRole(bytes32 role, address account) external view returns (bool);
  function initialize(
    address _guardian,
    address _manager,
    address _clearingHouse
  ) external;
  function isInitialized() external view returns (bool);
  function lastPrint(bytes32) external view returns (uint256);
  function manager() external view returns (address);
  function maxTwapDivergenceAprWad(bytes32) external view returns (uint256);
  function getVammImpliedAPR(bytes32 mktId) external view returns (uint256 apr1e18);
  function marketsStruct(
    bytes32 id
  ) external view returns (RateSwapVammLib.State memory m);
  function minPriceWindow(bytes32) external view returns (uint256);
  function prints(bytes32, uint256) external view returns (uint256 timestamp, uint256 p);
  function renounceRole(bytes32 role, address callerConfirmation) external;
  function revokeRole(bytes32 role, address account) external;
  function setParam(VammParam _param, bytes32 _mktId, uint256 _value) external;
  function solveForBaseNeededForQuote(
    bytes32 mktId,
    uint256 quoteOut,
    bool includeFee
  ) external view returns (uint256 baseIn);
  function supportsInterface(bytes4 interfaceId) external view returns (bool);
  function swap(
    bytes32 mktId,
    bool isBuy,
    uint256 amountIn,
    uint256 minAmountOut,
    address user
  ) external returns (uint256 out);
  function swapBaseIn(
    bytes32 mktId,
    uint256 baseIn
  ) external view returns (uint256 quoteOut);
  function swapQuoteIn(
    bytes32 mktId,
    uint256 quoteIn,
    bool includeFee
  ) external view returns (uint256 baseOut);
  function syncMarket(bytes32 mktId) external;
  function twapDivergenceState(
    bytes32 mktId
  ) external view returns (uint256 divergenceAprWad, uint256 boundAprWad);
  function version() external pure returns (uint256 major, uint256 minor, uint256 patch);
}
