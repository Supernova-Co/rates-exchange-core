// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
  AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
  NoncesUpgradeable
} from "@openzeppelin/contracts-upgradeable/utils/NoncesUpgradeable.sol";
import {
  PausableUpgradeable
} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {
  SignatureChecker
} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {
  EIP712Upgradeable
} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import { Errors } from "src/libraries/Errors.sol";

contract ClearingHouse is
  AccessControlUpgradeable,
  PausableUpgradeable,
  NoncesUpgradeable,
  EIP712Upgradeable
{
  bytes32 public constant ACCOUNTING_ROLE = keccak256("ACCOUNTING_ROLE");

  bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

  bytes32 public constant ROUTER_ROLE = keccak256("ROUTER_ROLE");

  bytes32 public constant WITHDRAW_TYPEHASH =
    keccak256(
      bytes(
        "withdraw(address collateral,uint256 amount,address user,uint256 deadline,uint256 nonce)"
      )
    );

  bytes32 public constant DEPOSIT_TYPEHASH =
    keccak256(
      bytes(
        "deposit(address collateral,uint256 amount,address user,uint256 deadline,uint256 nonce)"
      )
    );

  struct ClearingHouseStorage {
    mapping(address => mapping(address => uint256)) userToAccountCredit;
    mapping(address => mapping(address => uint256)) userToGasBalance;
    mapping(address => uint256) minimumGasForNewAccount;
    mapping(address => uint256) gasCostPerAction;
    mapping(address => uint256) gasAccrued;
    bool userInitiatedDisallowed;
    mapping(address => bool) isWhitelistedCollateral;
    mapping(address => uint256) scale;
  }

  bytes32 private constant ClearingHouseStorageLocation =
    0x48cf50de7239d44da7a54f86b7c1cdec59cb85e540798b905bfb18c4cd8b1800;

  function _getClearingHouseStorage()
    private
    pure
    returns (ClearingHouseStorage storage $)
  {
    assembly {
      $.slot := ClearingHouseStorageLocation
    }
  }

  constructor() {
    _disableInitializers();
  }

  function initialize(address _guardian, address _pauser) external initializer {
    _grantRole(DEFAULT_ADMIN_ROLE, _guardian);
    _grantRole(PAUSER_ROLE, _pauser);
    __EIP712_init("clearingHouse", "0.9.5");
  }

  function deposit(address collateral, uint256 amount) external whenNotPaused {
    _deposit(collateral, true, amount, msg.sender);
  }

  function withdraw(address collateral, uint256 amount) external whenNotPaused isAllowed {
    _withdraw(collateral, amount, msg.sender);
  }

  function depositWithPermit(
    address collateral,
    address user,
    uint256 amount,
    uint256 deadline,
    bytes memory signature,
    bytes memory assetPermitCalldata
  ) external whenNotPaused onlyRole(ROUTER_ROLE) {
    IERC20 asset = IERC20(collateral);
    uint assetPrior = asset.balanceOf(address(this));
    if (
      bytes4(assetPermitCalldata) != 0xd505accf &&
      bytes4(assetPermitCalldata) != 0x9fd5a6cf
    ) revert Errors.NotPermit();
    _requirePermitBoundTo(assetPermitCalldata, user, amount);
    if (deadline < block.timestamp) revert Errors.SignatureExpired();
    bytes32 structHash = keccak256(
      abi.encode(DEPOSIT_TYPEHASH, collateral, amount, user, deadline, _useNonce(user))
    );
    if (
      !SignatureChecker.isValidSignatureNow(user, _hashTypedDataV4(structHash), signature)
    ) revert Errors.InvalidSignature();
    (bool ok, ) = address(asset).call(assetPermitCalldata);
    if (!ok && asset.allowance(user, address(this)) < amount)
      revert Errors.PermitCallFailed();
    asset.transferFrom(user, address(this), amount);
    uint assetPost = asset.balanceOf(address(this));
    if (assetPost - assetPrior != amount) revert Errors.BadStateTransition();
    _deposit(collateral, false, amount, user);
    _debitGas(collateral, user);
  }

  function withdraw(
    address collateral,
    uint256 amount,
    address user,
    uint256 deadline,
    bytes memory signature
  ) external whenNotPaused onlyRole(ROUTER_ROLE) {
    if (signature.length == 0) revert Errors.InvalidSignatureLength();
    else {
      if (deadline < block.timestamp) revert Errors.SignatureExpired();
      bytes32 structHash = keccak256(
        abi.encode(WITHDRAW_TYPEHASH, collateral, amount, user, deadline, _useNonce(user))
      );
      if (
        !SignatureChecker.isValidSignatureNow(
          user,
          _hashTypedDataV4(structHash),
          signature
        )
      ) revert Errors.InvalidSignature();
    }
    _debitGas(collateral, user);
    _withdraw(collateral, amount, user);
  }

  function _requirePermitBoundTo(
    bytes memory _permitCalldata,
    address _user,
    uint256 _amount
  ) private view {
    if (_permitCalldata.length < 164) revert Errors.MalformedPermit();
    uint256 permitOwner;
    uint256 permitSpender;
    uint256 permitValue;
    assembly ("memory-safe") {
      let head := add(_permitCalldata, 36)
      permitOwner := mload(head)
      permitSpender := mload(add(head, 32))
      permitValue := mload(add(head, 64))
    }
    if (
      permitOwner != uint256(uint160(_user)) ||
      permitSpender != uint256(uint160(address(this))) ||
      permitValue < _amount
    ) revert Errors.PermitMismatch();
  }

  function _deposit(
    address _collateral,
    bool transferUnderlying,
    uint256 _amount,
    address _user
  ) internal {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    if (!$.isWhitelistedCollateral[_collateral]) revert Errors.CollateralNotAllowed();
    if (transferUnderlying)
      IERC20(_collateral).transferFrom(_user, address(this), _amount);
    uint256 credit = _amount * $.scale[_collateral];
    emit AccountCredited(_collateral, true, _user, credit);
    uint256 gasBalance = $.userToGasBalance[_collateral][_user];
    uint256 minimumGas = $.minimumGasForNewAccount[_collateral];
    if (gasBalance < $.gasCostPerAction[_collateral]) {
      uint256 topUp = minimumGas - gasBalance;
      if (credit < topUp) revert Errors.DepositBelowGasReserve(topUp);
      credit -= topUp;
      $.userToGasBalance[_collateral][_user] = minimumGas;
      emit AccountGasCredited(_collateral, _user, topUp);
    }
    $.userToAccountCredit[_collateral][_user] += credit;
  }

  function _withdraw(address _collateral, uint256 _amount, address _user) internal {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    if ($.scale[_collateral] == 0) revert Errors.CollateralNotAllowed();
    IERC20 asset = IERC20(_collateral);
    uint gasCredited;
    uint256 remaining = $.userToAccountCredit[_collateral][_user] - _amount;
    $.userToAccountCredit[_collateral][_user] = remaining;
    if (remaining == 0) {
      gasCredited = $.userToGasBalance[_collateral][_user];
      _amount += gasCredited;
      emit AccountGasDebited(_collateral, true, _user, gasCredited);
      $.userToGasBalance[_collateral][_user] = 0;
    }
    asset.transfer(_user, _amount / $.scale[_collateral]);
    emit AccountDebited(_collateral, true, _user, _amount);
  }

  function _debitGas(address collateral, address user) internal {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    if ($.scale[collateral] == 0) revert Errors.CollateralNotAllowed();
    uint256 cost = $.gasCostPerAction[collateral];
    uint256 bal = $.userToGasBalance[collateral][user];
    if (bal < cost) revert Errors.InsufficientGas();
    $.userToGasBalance[collateral][user] = bal - cost;
    $.gasAccrued[collateral] += cost;
    emit AccountGasDebited(collateral, false, user, cost);
  }

  function _creditGas(address _collateral, address _user, uint256 _amount) internal {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    if ($.scale[_collateral] == 0) revert Errors.CollateralNotAllowed();
    $.userToAccountCredit[_collateral][_user] -= _amount;
    $.userToGasBalance[_collateral][_user] += _amount;
    emit AccountGasCredited(_collateral, _user, _amount);
  }

  function _configureCollateral(
    address _collateral,
    bool _isAllowed,
    uint256 _minimumGasPerNewAccount,
    uint256 _gasCostPerAction,
    uint256 _scale
  ) internal {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    uint256 existingScale = $.scale[_collateral];
    if (existingScale != 0 && existingScale != _scale) revert Errors.ScaleImmutable();
    if (
      _scale == 0 ||
      _minimumGasPerNewAccount % _scale != 0 ||
      _gasCostPerAction > _minimumGasPerNewAccount
    ) revert Errors.InvalidParam();
    $.isWhitelistedCollateral[_collateral] = _isAllowed;
    $.gasCostPerAction[_collateral] = _gasCostPerAction;
    $.minimumGasForNewAccount[_collateral] = _minimumGasPerNewAccount;
    $.scale[_collateral] = _scale;
    emit CollateralConfigSet(
      _collateral,
      _isAllowed,
      _minimumGasPerNewAccount,
      _gasCostPerAction,
      _scale
    );
  }

  function credit(
    address collateral,
    address user,
    uint256 amount
  ) external onlyRole(ACCOUNTING_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    $.userToAccountCredit[collateral][user] += amount;
    emit AccountCredited(collateral, false, user, amount);
  }

  function debit(
    address collateral,
    address user,
    uint256 amount
  ) external onlyRole(ACCOUNTING_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    $.userToAccountCredit[collateral][user] -= amount;
    emit AccountDebited(collateral, false, user, amount);
  }

  function debitGas(address collateral, address user) external onlyRole(ROUTER_ROLE) {
    _debitGas(collateral, user);
  }

  function creditGas(
    address collateral,
    address user,
    uint256 amount
  ) external onlyRole(ROUTER_ROLE) {
    _creditGas(collateral, user, amount);
  }

  function configureCollateral(
    address _collateral,
    bool _isAllowed,
    uint256 _minimumGasPerNewAccount,
    uint256 _gasCostPerAction,
    uint256 _scale
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    _configureCollateral(
      _collateral,
      _isAllowed,
      _minimumGasPerNewAccount,
      _gasCostPerAction,
      _scale
    );
  }

  function setGasForAction(
    address collateral,
    uint256 _gasCostPerAction
  ) public onlyRole(DEFAULT_ADMIN_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    if (_gasCostPerAction > $.minimumGasForNewAccount[collateral])
      revert Errors.InvalidParam();
    emit GasForPerActionSet(
      collateral,
      $.gasCostPerAction[collateral],
      _gasCostPerAction
    );
    $.gasCostPerAction[collateral] = _gasCostPerAction;
  }

  function setMinimumGasForNewAccount(
    address _collateral,
    uint256 _minimumGasForNewAccount
  ) public onlyRole(DEFAULT_ADMIN_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    uint256 scale = $.scale[_collateral];
    if (scale == 0) revert Errors.CollateralNotAllowed();
    if (
      _minimumGasForNewAccount % scale != 0 ||
      _minimumGasForNewAccount < $.gasCostPerAction[_collateral]
    ) revert Errors.InvalidParam();
    emit MinimumGasForNewAccountSet(
      _collateral,
      $.minimumGasForNewAccount[_collateral],
      _minimumGasForNewAccount
    );
    $.minimumGasForNewAccount[_collateral] = _minimumGasForNewAccount;
  }

  function setIsUserInitiatedDisallowed(
    bool isDisallowed
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    $.userInitiatedDisallowed = isDisallowed;
    emit UserInitiatedDisallowedFlagSet(isDisallowed);
  }

  function sweepGasAccrued(
    address collateral,
    address to
  ) external onlyRole(DEFAULT_ADMIN_ROLE) {
    ClearingHouseStorage storage $ = _getClearingHouseStorage();
    uint256 scale = $.scale[collateral];
    if (scale == 0) revert Errors.CollateralNotAllowed();
    if (to == address(0)) revert Errors.ZeroAddress();
    uint256 tokens = $.gasAccrued[collateral] / scale;
    uint256 amount = tokens * scale;
    $.gasAccrued[collateral] -= amount;
    IERC20(collateral).transfer(to, tokens);
    emit GasAccruedSwept(collateral, to, amount);
  }

  function pause() external onlyRole(PAUSER_ROLE) {
    _pause();
  }

  function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
    _unpause();
  }

  modifier isAllowed() {
    if (userInitiatedDisallowed()) revert Errors.OnlyRelayer();
    _;
  }

  function DOMAIN_SEPARATOR() external view returns (bytes32) {
    return _domainSeparatorV4();
  }

  function version() public pure returns (uint major, uint minor, uint patch) {
    return (1, 2, 0);
  }

  function userToAccountCredit(
    address collateral,
    address user
  ) public view returns (uint256) {
    return _getClearingHouseStorage().userToAccountCredit[collateral][user];
  }

  function userToGasBalance(
    address collateral,
    address user
  ) public view returns (uint256) {
    return _getClearingHouseStorage().userToGasBalance[collateral][user];
  }

  function minimumGasForNewAccount(address collateral) public view returns (uint256) {
    return _getClearingHouseStorage().minimumGasForNewAccount[collateral];
  }

  function gasCostPerAction(address collateral) public view returns (uint256) {
    return _getClearingHouseStorage().gasCostPerAction[collateral];
  }

  function gasAccrued(address collateral) public view returns (uint256) {
    return _getClearingHouseStorage().gasAccrued[collateral];
  }

  function userInitiatedDisallowed() public view returns (bool) {
    return _getClearingHouseStorage().userInitiatedDisallowed;
  }

  function isWhitelistedCollateral(address collateral) public view returns (bool) {
    return _getClearingHouseStorage().isWhitelistedCollateral[collateral];
  }

  event AccountGasCredited(
    address indexed collateral,
    address indexed user,
    uint256 amount
  );
  event AccountGasDebited(
    address indexed collateral,
    bool indexed isWithdraw,
    address indexed user,
    uint256 amount
  );
  event AccountCredited(
    address indexed collateral,
    bool indexed isDeposit,
    address indexed account,
    uint256 amount
  );
  event AccountDebited(
    address indexed collateral,
    bool indexed isWithdraw,
    address indexed account,
    uint256 amount
  );
  event GasForPerActionSet(
    address indexed collateral,
    uint256 oldGasForAction,
    uint256 newGasForAction
  );
  event MinimumGasForNewAccountSet(
    address indexed collateral,
    uint256 oldGasMin,
    uint256 newGasMin
  );
  event CollateralConfigSet(
    address indexed collateral,
    bool isAllowed,
    uint256 minimumGasPerNewAccount,
    uint256 gasCostPerAction,
    uint256 scale
  );
  event UserInitiatedDisallowedFlagSet(bool isDisallowed);
  event GasAccruedSwept(address indexed collateral, address indexed to, uint256 amount);
}
