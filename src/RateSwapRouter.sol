// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {
  AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
  EIP712Upgradeable
} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {
  SignatureChecker
} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import { SuperRateSwapVAMMSingleton } from "src/vAMM/vAMMSingleton.sol";
import { Vault } from "src/vAMM/Vault.sol";
import {
  NoncesUpgradeable
} from "@openzeppelin/contracts-upgradeable/utils/NoncesUpgradeable.sol";
import { OrderBook } from "src/OrderBook/OrderBook.sol";
import { Manager } from "src/Manager.sol";
import { ClearingHouse } from "src/ClearingHouse.sol";
import { Errors } from "src/libraries/Errors.sol";
import { RateSwapVammLib } from "src/vAMM/RateSwapVammLib.sol";
import { RouteSolverLib } from "src/libraries/RouteSolverLib.sol";

contract RateSwapRouter is
  AccessControlUpgradeable,
  EIP712Upgradeable,
  NoncesUpgradeable
{
  using RateSwapVammLib for RateSwapVammLib.State;

  bytes32 public constant CANCELALLORDERS_TYPEHASH =
    keccak256(
      bytes("CancelAllOrders(bytes32 mktId,address user,uint256 deadline,uint256 nonce)")
    );

  bytes32 public constant SWAP_TYPEHASH =
    keccak256(
      bytes(
        "Swap(bytes32 mktId,bool onlyUseBook,bool onlyUseAmm,bool isLong,uint256 amountIn,uint256 minAmountOut,address user,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant PLACEASK_TYPEHASH =
    keccak256(
      bytes(
        "PlaceAsk(bytes32 mktId,address user,uint256 limitRay,uint256 size,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant PLACEBID_TYPEHASH =
    keccak256(
      bytes(
        "PlaceBid(bytes32 mktId,address user,uint256 limitRay,uint256 size,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant CANCELORDER_TYPEHASH =
    keccak256(
      bytes(
        "CancelOrder(bytes32 mktId,uint256 orderId,address user,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant DEPOSITTOMARKET_TYPEHASH =
    keccak256(
      bytes(
        "DepositToMarket(bytes32 mktId,address user,uint256 amount,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant WITHDRAWFROMMARKET_TYPEHASH =
    keccak256(
      bytes(
        "WithdrawFromMarket(bytes32 mktId,address user,uint256 amount,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant CREDITGAS_TYPEHASH =
    keccak256(
      bytes(
        "CreditGas(address collateral,address user,uint256 amount,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant SESSION_TYPEHASH =
    keccak256(
      bytes(
        "OpenSession(address user,address delegate,uint64 validAfter,uint64 validUntil,uint96 flags,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant DEPOSITTOVAULT_TYPEHASH =
    keccak256(
      bytes(
        "DepositToVault(bytes32 mktId,address user,uint256 amount,uint256 minShares,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant WITHDRAWFROMVAULT_TYPEHASH =
    keccak256(
      bytes(
        "WithdrawFromVault(bytes32 mktId,address user,uint256 shares,uint256 minAssets,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant RELAYER_ROLE = keccak256("RELAYER_ROLE");

  struct SessionAuth {
    uint64 validAfter;
    uint64 validUntil;
    uint96 flags;
  }

  struct RateSwapRouterStorage {
    OrderBook orderBook;
    SuperRateSwapVAMMSingleton vammSingleton;
    Manager manager;
    ClearingHouse clearingHouse;
    address relayer;
    bool sessionsDisabled;
    mapping(address => mapping(address => SessionAuth)) session;
    bool __deprecatedUserInitiatedDisallowed;
    address __deprecatedTpslExecutor;
    uint256 routerSolverWindowTicks;
    mapping(address => uint256) vaultWithdrawNonces;
  }

  bytes32 private constant RateSwapRouterStorageLocation =
    0x1c54c40283249c3e5a1618827b36cb7d8d006d436719a4caa2b105dcfea2fb00;

  function _getRateSwapRouterStorage()
    private
    pure
    returns (RateSwapRouterStorage storage $)
  {
    assembly {
      $.slot := RateSwapRouterStorageLocation
    }
  }

  constructor() {
    _disableInitializers();
  }

  function initialize(
    address _guardian,
    address _orderBook,
    address _vamm,
    address _manager,
    address _clearingHouse,
    address _relayer
  ) external initializer {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    __EIP712_init("superRateSwapRouter", "0.9.5");
    $.orderBook = OrderBook(_orderBook);
    $.vammSingleton = SuperRateSwapVAMMSingleton(_vamm);
    $.manager = Manager(_manager);
    $.clearingHouse = ClearingHouse(_clearingHouse);
    $.relayer = _relayer;
    $.routerSolverWindowTicks = 255;
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    _grantRole(RELAYER_ROLE, _relayer);
  }

  function setManager(address _manager) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    emit ManagerSet(address($.manager), _manager);
    $.manager = Manager(_manager);
  }

  function setClearingHouse(
    address _clearingHouse
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    emit ClearingHouseSet(address($.clearingHouse), _clearingHouse);
    $.clearingHouse = ClearingHouse(_clearingHouse);
  }

  function setVamm(address _vamm) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    emit VammSet(address($.vammSingleton), _vamm);
    $.vammSingleton = SuperRateSwapVAMMSingleton(_vamm);
  }

  function setRelayer(address _relayer) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    address old = $.relayer;
    emit RelayerSet(old, _relayer);
    if (old != address(0) && old != _relayer) _revokeRole(RELAYER_ROLE, old);
    if (_relayer != address(0)) _grantRole(RELAYER_ROLE, _relayer);
    $.relayer = _relayer;
  }

  function setOrderBook(address _orderbook) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    emit OrderbookSet(address($.orderBook), _orderbook);
    $.orderBook = OrderBook(_orderbook);
  }

  function routerSolverWindowTicks() public view returns (uint256) {
    return _getRateSwapRouterStorage().routerSolverWindowTicks;
  }

  function setRouterSolverWindowTicks(
    uint256 newWindowTicks
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    if (newWindowTicks < 64 || newWindowTicks > 1024) revert Errors.InvalidWindow();
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    emit SolverWindowTicksSet($.routerSolverWindowTicks, newWindowTicks);
    $.routerSolverWindowTicks = newWindowTicks;
  }

  function setSessionsDisabled(bool _status) external onlyRole(DEFAULT_ADMIN_ROLE) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    $.sessionsDisabled = _status;
    emit SetSessionsDisabled(_status);
  }

  function openSession(
    address user,
    address delegate,
    uint64 validAfter,
    uint64 validUntil,
    uint96 flags,
    uint256 deadline,
    bytes calldata signature
  ) external {
    if (delegate != msg.sender) revert Errors.InvalidCaller();
    if (delegate != relayer()) revert Errors.InvalidCaller();
    if (deadline < block.timestamp) revert Errors.SignatureExpired();
    uint256 nonce = _useNonce(user);
    bytes32 structHash = keccak256(
      abi.encode(
        SESSION_TYPEHASH,
        user,
        delegate,
        validAfter,
        validUntil,
        flags,
        deadline,
        nonce
      )
    );

    if (
      !SignatureChecker.isValidSignatureNow(user, _hashTypedDataV4(structHash), signature)
    ) {
      revert Errors.InvalidSignature();
    }
    if (validAfter > validUntil) revert Errors.InvalidTimestamps();

    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    $.session[user][delegate] = SessionAuth({
      validAfter: validAfter,
      validUntil: validUntil,
      flags: flags
    });
    emit SessionEnabled(user, delegate, validAfter, validUntil);
  }

  function closeSession(address delegate) external {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    delete $.session[msg.sender][delegate];
    emit SessionDisabled(msg.sender, delegate);
  }

  function _isAuthorizedSession(
    address user,
    bytes memory signature
  ) internal view returns (bool) {
    return signature.length == 0 && _hasActiveSession(user, msg.sender);
  }

  function _hasActiveSession(
    address user,
    address delegate
  ) internal view returns (bool) {
    if (sessionsDisabled()) return false;
    SessionAuth memory s = session(user, delegate);
    if (block.timestamp < s.validAfter) return false;
    if (block.timestamp > s.validUntil) return false;
    return true;
  }

  function placeBid(
    bytes32 mktId,
    address user,
    uint256 limitRate,
    uint256 size,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256 orderId, uint256 tick) {
    if (!_isAuthorizedSession(user, signature)) {
      bytes32 h = keccak256(
        abi.encode(
          PLACEBID_TYPEHASH,
          mktId,
          user,
          limitRate,
          size,
          deadline,
          _useNonce(user)
        )
      );
      _verifySignature(user, deadline, signature, h);
    }
    _debitGas(mktId, user);
    (orderId, tick) = orderBook().placeBid(mktId, user, 1e27 + limitRate, size);
  }

  function placeAsk(
    bytes32 mktId,
    address user,
    uint256 limitRate,
    uint256 size,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256 orderId, uint256 tick) {
    if (!_isAuthorizedSession(user, signature)) {
      bytes32 h = keccak256(
        abi.encode(
          PLACEASK_TYPEHASH,
          mktId,
          user,
          limitRate,
          size,
          deadline,
          _useNonce(user)
        )
      );
      _verifySignature(user, deadline, signature, h);
    }
    _debitGas(mktId, user);
    (orderId, tick) = orderBook().placeAsk(mktId, user, 1e27 + limitRate, size);
  }

  function swap(
    bytes32 mktId,
    bool onlyUseBook,
    bool onlyUseAmm,
    bool isLong,
    uint256 sizeIn,
    uint256 minOut,
    address user,
    uint256 deadline,
    bytes memory signature
  )
    external
    onlyRole(RELAYER_ROLE)
    returns (uint filled, uint256 out, uint256 effectivePriceRate)
  {
    if (!_isAuthorizedSession(user, signature)) {
      uint256 nonce = _useNonce(user);
      bytes32 h;
      {
        h = keccak256(
          abi.encode(
            SWAP_TYPEHASH,
            mktId,
            onlyUseBook,
            onlyUseAmm,
            isLong,
            sizeIn,
            minOut,
            user,
            deadline,
            nonce
          )
        );
      }
      _verifySignature(user, deadline, signature, h);
    }
    _debitGas(mktId, user);
    (filled, out, effectivePriceRate) = _swap(
      mktId,
      onlyUseBook,
      onlyUseAmm,
      isLong,
      sizeIn,
      minOut,
      user
    );
  }

  function cancelOrder(
    bytes32 mktId,
    uint256 orderId,
    address user,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256 remainingSize) {
    if (!_isAuthorizedSession(user, signature)) {
      bytes32 h = keccak256(
        abi.encode(CANCELORDER_TYPEHASH, mktId, orderId, user, deadline, _useNonce(user))
      );
      _verifySignature(user, deadline, signature, h);
    }
    _debitGas(mktId, user);
    remainingSize = orderBook().cancel(mktId, orderId, user);
  }

  function cancelAllOrders(
    bytes32 mktId,
    address user,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256) {
    if (!_isAuthorizedSession(user, signature)) {
      bytes32 h = keccak256(
        abi.encode(CANCELALLORDERS_TYPEHASH, mktId, user, deadline, _useNonce(user))
      );
      _verifySignature(user, deadline, signature, h);
    }
    _debitGas(mktId, user);
    return orderBook().cancelAllOrders(mktId, user);
  }

  function depositToMarket(
    bytes32 mktId,
    address user,
    uint256 amount,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) {
    bytes32 h = keccak256(
      abi.encode(DEPOSITTOMARKET_TYPEHASH, mktId, user, amount, deadline, _useNonce(user))
    );
    _verifySignature(user, deadline, signature, h);
    _depositToMarket(mktId, user, amount);
    _debitGas(mktId, user);
  }

  function withdrawFromMarket(
    bytes32 mktId,
    address user,
    uint256 amount,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) {
    bytes32 h = keccak256(
      abi.encode(
        WITHDRAWFROMMARKET_TYPEHASH,
        mktId,
        user,
        amount,
        deadline,
        _useNonce(user)
      )
    );
    _verifySignature(user, deadline, signature, h);
    checkOpenOrders(mktId, user);
    _debitGas(mktId, user);
    _withdrawFromMarket(mktId, user, amount);
  }

  function creditGas(
    address collateral,
    address user,
    uint256 amount,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) {
    bytes32 h = keccak256(
      abi.encode(CREDITGAS_TYPEHASH, collateral, user, amount, deadline, _useNonce(user))
    );
    _verifySignature(user, deadline, signature, h);
    _creditGas(collateral, user, amount);
    clearingHouse().debitGas(collateral, user);
  }

  function depositToVault(
    bytes32 mktId,
    address user,
    uint256 amount,
    uint256 minShares,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256 shares) {
    bytes32 h = keccak256(
      abi.encode(
        DEPOSITTOVAULT_TYPEHASH,
        mktId,
        user,
        amount,
        minShares,
        deadline,
        _useNonce(user)
      )
    );
    _verifySignature(user, deadline, signature, h);
    _debitGas(mktId, user);
    shares = _depositToVault(mktId, user, amount);
    if (shares < minShares) revert Errors.TooLittleOut();
  }

  function withdrawFromVault(
    bytes32 mktId,
    address user,
    uint256 shares,
    uint256 minAssets,
    uint256 deadline,
    bytes memory signature
  ) external onlyRole(RELAYER_ROLE) returns (uint256 amount) {
    bytes32 h = keccak256(
      abi.encode(
        WITHDRAWFROMVAULT_TYPEHASH,
        mktId,
        user,
        shares,
        minAssets,
        deadline,
        _useVaultWithdrawNonce(user)
      )
    );
    _verifySignature(user, deadline, signature, h);

    amount = _withdrawFromVault(mktId, user, shares);
    if (amount < minAssets) revert Errors.TooLittleOut();
    _debitGas(mktId, user);
  }

  function pushOracleAndBatch(
    bytes[] calldata calls,
    address oracleTarget,
    bytes calldata data
  ) external onlyRole(RELAYER_ROLE) returns (bytes[] memory results) {
    if (oracleTarget != address(manager().globalOracle()))
      revert Errors.OracleNotRegistered();
    (bool ok, bytes memory err) = oracleTarget.call(data);
    if (!ok) {
      if (err.length > 0) {
        assembly {
          revert(add(err, 0x20), mload(err))
        }
      } else {
        revert Errors.BatchCallFailed();
      }
    }
    return _batchExecute(calls);
  }

  function _batchExecute(bytes[] memory data) internal returns (bytes[] memory results) {
    uint256 len = data.length;
    results = new bytes[](len);

    bytes memory operation;
    for (uint256 i; i < len; ++i) {
      operation = data[i];
      bool ok;
      bytes memory ret;
      bytes4 selector;
      assembly {
        selector := mload(add(operation, 32))
      }
      if (
        selector == 0x95becdcb || selector == ClearingHouse.depositWithPermit.selector
      ) {
        (ok, ret) = address(clearingHouse()).call(data[i]);
      } else {
        (ok, ret) = address(this).delegatecall(data[i]);
      }

      if (!ok) {
        if (ret.length > 0) {
          assembly {
            revert(add(ret, 0x20), mload(ret))
          }
        } else {
          revert Errors.BatchCallFailed();
        }
      }
      results[i] = ret;
    }
  }

  function _verifySignature(
    address user,
    uint256 deadline,
    bytes memory signature,
    bytes32 structHash
  ) internal view {
    if (signature.length == 0) revert Errors.InvalidSignature();
    if (deadline < block.timestamp) revert Errors.SignatureExpired();
    if (
      !SignatureChecker.isValidSignatureNow(user, _hashTypedDataV4(structHash), signature)
    ) revert Errors.InvalidSignature();
  }

  function _useVaultWithdrawNonce(address user) internal returns (uint256) {
    RateSwapRouterStorage storage $ = _getRateSwapRouterStorage();
    unchecked {
      return type(uint256).max - $.vaultWithdrawNonces[user]++;
    }
  }

  struct OICapSnapshot {
    uint256 longWad;
    uint256 shortWad;
    uint256 feeLongWad;
    uint256 feeShortWad;
  }

  function _oiCapSnapshot(
    bytes32 mktId,
    Vault v
  ) internal view returns (OICapSnapshot memory snap, uint256 capWad) {
    (snap.longWad, snap.shortWad, capWad) = v.openInterestState(mktId);
    int256 q = manager().swapFeeRecipientQuote(mktId);
    if (q > 0) snap.feeLongWad = uint256(q);
    if (q < 0) snap.feeShortWad = uint256(-q);
  }

  function _enforceOICap(bytes32 mktId, OICapSnapshot memory pre, Vault v) internal view {
    (OICapSnapshot memory post, uint256 capWad) = _oiCapSnapshot(mktId, v);
    uint256 preSide = pre.feeLongWad > pre.longWad ? 0 : pre.longWad - pre.feeLongWad;
    uint256 postSide = post.feeLongWad > post.longWad
      ? 0
      : post.longWad - post.feeLongWad;
    if (postSide > preSide && postSide > capWad) revert Errors.ViolatesOpenInterestCap();
    preSide = pre.feeShortWad > pre.shortWad ? 0 : pre.shortWad - pre.feeShortWad;
    postSide = post.feeShortWad > post.shortWad ? 0 : post.shortWad - post.feeShortWad;
    if (capWad != 0 && postSide > preSide && postSide > capWad)
      revert Errors.ViolatesOpenInterestCap();
  }

  function _enforceTwapDivergence(
    bytes32 mktId,
    uint256 preDivergenceAprWad
  ) internal view {
    (uint256 postDivergenceAprWad, uint256 boundAprWad) = vammSingleton()
      .twapDivergenceState(mktId);
    if (boundAprWad == 0) return;
    if (postDivergenceAprWad > preDivergenceAprWad && postDivergenceAprWad > boundAprWad)
      revert Errors.ViolatesTwapDivergenceBound();
  }

  function _swap(
    bytes32 mktId,
    bool onlyUseBook,
    bool onlyUseAmm,
    bool isLong,
    uint256 sizeIn,
    uint256 minOut,
    address _user
  ) internal returns (uint filled, uint256 out, uint256 effectivePriceRate) {
    Vault v = manager().vault();
    manager().syncFunding(mktId);
    Manager.Position memory userBefore = manager().fetchPosition(mktId, _user);
    (OICapSnapshot memory pre, ) = _oiCapSnapshot(mktId, v);
    (uint256 preDivergenceAprWad, ) = vammSingleton().twapDivergenceState(mktId);
    (filled, out, effectivePriceRate) = _swapUnchecked(
      mktId,
      onlyUseBook,
      onlyUseAmm,
      isLong,
      sizeIn,
      minOut,
      _user
    );
    _requireSolventAfterSwap(mktId, _user, userBefore);
    _enforceOICap(mktId, pre, v);
    _enforceTwapDivergence(mktId, preDivergenceAprWad);
  }

  function _requireSolventAfterSwap(
    bytes32 mktId,
    address _user,
    Manager.Position memory userBefore
  ) internal view {
    Manager m = manager();
    Manager.Position memory userAfter = m.getPosition(mktId, _user, false);
    if (
      !m.checkSolventAfterChange(
        mktId,
        _user,
        userBefore.quote,
        userBefore.base,
        userAfter
      )
    ) revert Errors.SolvencyCheckFailed();
  }

  function _swapUnchecked(
    bytes32 mktId,
    bool onlyUseBook,
    bool onlyUseAmm,
    bool isLong,
    uint256 sizeIn,
    uint256 minOut,
    address _user
  ) internal returns (uint filled, uint256 out, uint256 effectivePriceRate) {
    if (onlyUseBook && onlyUseAmm)
      return _swapRouted(mktId, isLong, sizeIn, minOut, _user);
    if (!onlyUseBook && !onlyUseAmm) revert Errors.InvalidOption();
    if (onlyUseBook) {
      if (isLong) {
        (filled, effectivePriceRate, out) = orderBook().marketBuy(
          OrderBook.MktBuyParams({
            mktId: mktId,
            sizeBase: sizeIn,
            maxRateRay: type(uint256).max,
            taker: _user,
            bestAskRay: 0,
            stopAtBound: false,
            vammCrossover: false,
            levels: 0
          })
        );
      } else {
        (out, effectivePriceRate, filled) = orderBook().marketSell(
          OrderBook.MktSellParams({
            mktId: mktId,
            sizeQuote: sizeIn,
            minRateRay: 0,
            taker: _user,
            bestBidRay: 0,
            sizeBase: 0,
            stopAtBound: false,
            vammCrossover: false,
            levels: 0
          })
        );
      }
      if (out < minOut) revert Errors.TooLittleOut();
    }
    if (onlyUseAmm) {
      if (manager().vault().isMatchedMarket(mktId))
        revert Errors.VammDisabledInMatchedMode();
      out = vammSingleton().swap(mktId, isLong, sizeIn, minOut, _user);
      if (out == 0) revert Errors.ZeroOut();
      if (isLong) {
        effectivePriceRate = (sizeIn * 1e27) / out;
      } else {
        effectivePriceRate = (out * 1e27) / sizeIn;
      }
      filled = sizeIn;
    }
  }

  function _swapRouted(
    bytes32 mktId,
    bool isLong,
    uint256 sizeIn,
    uint256 minOut,
    address _user
  ) internal returns (uint256 filled, uint256 out, uint256 effectivePriceRate) {
    if (sizeIn == 0) revert Errors.ZeroIn();
    (filled, out) = isLong
      ? _routedBuy(mktId, sizeIn, _user)
      : _routedSell(mktId, sizeIn, _user);
    if (out == 0) revert Errors.ZeroOut();
    if (out < minOut) revert Errors.TooLittleOut();
    effectivePriceRate = isLong ? (sizeIn * 1e27) / out : (out * 1e27) / sizeIn;
  }

  function _routedBuy(
    bytes32 mktId,
    uint256 baseIn,
    address _user
  ) internal returns (uint256 filled, uint256 out) {
    Vault v = manager().vault();
    bool matched = v.isMatchedMarket(mktId);
    if (matched || v.isVammSideBlocked(mktId, true)) {
      (filled, , out) = orderBook().marketBuy(
        OrderBook.MktBuyParams({
          mktId: mktId,
          sizeBase: baseIn,
          maxRateRay: type(uint256).max,
          taker: _user,
          bestAskRay: 0,
          stopAtBound: true,
          vammCrossover: false,
          levels: 0
        })
      );
      if (filled + 1 < baseIn) {
        if (matched) revert Errors.VammDisabledInMatchedMode();
        revert Errors.VaultExceedsRiskParams();
      }
      return (filled, out);
    }
    (filled, , out) = orderBook().marketBuy(
      OrderBook.MktBuyParams({
        mktId: mktId,
        sizeBase: baseIn,
        maxRateRay: type(uint256).max,
        taker: _user,
        bestAskRay: 0,
        stopAtBound: true,
        vammCrossover: true,
        levels: _getRateSwapRouterStorage().routerSolverWindowTicks
      })
    );
    if (filled < baseIn) {
      uint256 vammOut = vammSingleton().swap(mktId, true, baseIn - filled, 0, _user);
      if (vammOut != 0) {
        out += vammOut;
        filled = baseIn;
      }
    }
  }

  function _routedSell(
    bytes32 mktId,
    uint256 quoteIn,
    address _user
  ) internal returns (uint256 filled, uint256 out) {
    Vault v = manager().vault();
    bool matched = v.isMatchedMarket(mktId);
    if (matched || v.isVammSideBlocked(mktId, false)) {
      (out, , filled) = orderBook().marketSell(
        OrderBook.MktSellParams({
          mktId: mktId,
          sizeQuote: quoteIn,
          minRateRay: 0,
          taker: _user,
          bestBidRay: 0,
          sizeBase: 0,
          stopAtBound: true,
          vammCrossover: false,
          levels: 0
        })
      );
      if (filled < quoteIn) {
        (, , uint256 sellable) = orderBook().quoteMarketSell(mktId, quoteIn - filled, 0);
        if (sellable != 0 || orderBook().bestBid(mktId) == 0) {
          if (matched) revert Errors.VammDisabledInMatchedMode();
          revert Errors.VaultExceedsRiskParams();
        }
      }
      return (filled, out);
    }
    (out, , filled) = orderBook().marketSell(
      OrderBook.MktSellParams({
        mktId: mktId,
        sizeQuote: quoteIn,
        minRateRay: 0,
        taker: _user,
        bestBidRay: 0,
        sizeBase: 0,
        stopAtBound: true,
        vammCrossover: true,
        levels: _getRateSwapRouterStorage().routerSolverWindowTicks
      })
    );
    if (filled < quoteIn) {
      uint256 vammOut = vammSingleton().swap(mktId, false, quoteIn - filled, 0, _user);
      if (vammOut != 0) {
        out += vammOut;
        filled = quoteIn;
      }
    }
  }

  function solveRouteSell(
    bytes32 mktId,
    uint256 quoteToSell,
    uint256 maxSteps
  ) public view returns (uint256 bookQuote, uint256 minRateRay, uint256 bookBaseEst) {
    return
      RouteSolverLib.solveRouteSell(
        orderBook(),
        vammSingleton(),
        mktId,
        quoteToSell,
        maxSteps
      );
  }

  function solveRouteBuy(
    bytes32 mktId,
    uint256 quoteToBuy,
    uint256 maxSteps
  ) public view returns (uint256 bookQuote, uint256 maxRateRay, uint256 bookBaseEst) {
    return
      RouteSolverLib.solveRouteBuy(
        orderBook(),
        vammSingleton(),
        mktId,
        quoteToBuy,
        maxSteps
      );
  }

  function solveRouteBuyBase(
    bytes32 mktId,
    uint256 baseToSpend,
    uint256 maxSteps
  ) public view returns (uint256 bookBase, uint256 maxRateRay) {
    return
      RouteSolverLib.solveRouteBuyBase(
        orderBook(),
        vammSingleton(),
        mktId,
        baseToSpend,
        maxSteps
      );
  }

  function _depositToMarket(bytes32 mktId, address user, uint256 amountBase) internal {
    uint maturity = vammSingleton().getMaturity(mktId);
    if (block.timestamp >= maturity) revert Errors.MarketMatured();
    manager().depositToMarket(mktId, user, amountBase);
  }

  function _withdrawFromMarket(bytes32 mktId, address user, uint256 amountBase) internal {
    manager().withdrawFromMarket(mktId, user, amountBase);
  }

  function _debitGas(bytes32 mktId, address user) internal {
    (, , , address collateral) = manager().marketToGlobalState(mktId);
    clearingHouse().debitGas(collateral, user);
  }

  function _creditGas(address collateral, address user, uint256 amount) internal {
    clearingHouse().creditGas(collateral, user, amount);
  }

  function _depositToVault(
    bytes32 mktId,
    address user,
    uint256 amount
  ) internal returns (uint256 shares) {
    shares = Vault(manager().vault()).depositToVault(mktId, user, amount);
  }

  function _withdrawFromVault(
    bytes32 mktId,
    address user,
    uint256 shares
  ) internal returns (uint256 amount) {
    amount = Vault(manager().vault()).withdrawFromVault(mktId, user, shares);
  }

  function DOMAIN_SEPARATOR() external view returns (bytes32) {
    return _domainSeparatorV4();
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  function orderBook() public view returns (OrderBook) {
    return _getRateSwapRouterStorage().orderBook;
  }

  function vammSingleton() public view returns (SuperRateSwapVAMMSingleton) {
    return _getRateSwapRouterStorage().vammSingleton;
  }

  function manager() public view returns (Manager) {
    return _getRateSwapRouterStorage().manager;
  }

  function clearingHouse() public view returns (ClearingHouse) {
    return _getRateSwapRouterStorage().clearingHouse;
  }

  function relayer() public view returns (address) {
    return _getRateSwapRouterStorage().relayer;
  }

  function sessionsDisabled() public view returns (bool) {
    return _getRateSwapRouterStorage().sessionsDisabled;
  }

  function vaultWithdrawNonces(address user) public view returns (uint256) {
    unchecked {
      return type(uint256).max - _getRateSwapRouterStorage().vaultWithdrawNonces[user];
    }
  }

  function checkOpenOrders(bytes32 mktId, address user) public view {
    if (orderBook().hasUserOrders(mktId, user)) revert Errors.HasOpenOrders();
  }

  function session(
    address user,
    address delegate
  ) public view returns (SessionAuth memory auth) {
    return _getRateSwapRouterStorage().session[user][delegate];
  }

  event ClearingHouseSet(address oldClearingHouse, address newClearingHouse);
  event ManagerSet(address oldManager, address newManager);
  event VammSet(address oldVamm, address newVamm);
  event RelayerSet(address oldRelayer, address newRelayer);
  event OrderbookSet(address oldOrderbook, address newOrderbook);
  event SetSessionsDisabled(bool isDisabled);
  event SessionEnabled(
    address indexed user,
    address indexed delegate,
    uint256 validAfter,
    uint256 validUntil
  );
  event SessionDisabled(address indexed user, address indexed delegate);
  event SolverWindowTicksSet(uint256 oldWindowTicks, uint256 newWindowTicks);
}
