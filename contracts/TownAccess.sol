// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OwnableUpgradeable} from '@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol';
import {UUPSUpgradeable} from '@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol';
import {ReentrancyGuardUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol';

interface IEmergencyStop {
    function paused() external view returns (bool);
}

abstract contract TownAccess is OwnableUpgradeable, UUPSUpgradeable, ReentrancyGuardUpgradeable {
    error EmergencyPaused();
    error Unauthorized();
    error InvalidInput();
    error AlreadyProcessed();
    error Expired();
    error TransferFailed();

    /// @custom:storage-location erc7201:town.storage.Access
    struct AccessStorage {
        address operator;
        mapping(bytes32 => bool) processed;
        address pauseController;
    }

    function _access() private pure returns (AccessStorage storage s) {
        bytes32 slot =
            keccak256(abi.encode(uint256(keccak256('town.storage.Access')) - 1)) &
                ~bytes32(uint256(255));
        assembly {
            s.slot := slot
        }
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function __TownAccess_init(address admin, address executor) internal onlyInitializing {
        __Ownable_init(admin);
        __UUPSUpgradeable_init();
        __ReentrancyGuard_init();
        _setOperator(executor);
    }

    event OperatorChanged(address indexed previous, address indexed current);

    event PauseControllerChanged(address indexed previous, address indexed current);

    function pauseController() public view returns (address) {
        return _access().pauseController;
    }

    function setPauseController(address controller) external onlyOwner {
        IEmergencyStop(controller).paused();
        emit PauseControllerChanged(pauseController(), controller);
        _access().pauseController = controller;
    }

    modifier whenOperational() {
        if (IEmergencyStop(pauseController()).paused()) revert EmergencyPaused();
        _;
    }

    function operator() public view returns (address) {
        return _access().operator;
    }

    function processed(bytes32 id) public view returns (bool) {
        return _access().processed[id];
    }

    function _setOperator(address executor) internal virtual {
        emit OperatorChanged(operator(), executor);
        _access().operator = executor;
    }

    function setOperator(address executor) external onlyOwner {
        _setOperator(executor);
    }

    modifier onlyOperator() {
        if (msg.sender != operator()) revert Unauthorized();
        _;
    }

    function _consume(bytes32 id) internal {
        if (id == bytes32(0)) revert InvalidInput();
        if (processed(id)) revert AlreadyProcessed();
        _access().processed[id] = true;
    }

    function _checkDeadline(bytes32 id, uint64 deadline) internal view {
        if (uint64(bytes8(id)) != deadline) revert InvalidInput();
        if (block.timestamp >= deadline) revert Expired();
    }

    function _pay(address recipient, uint256 amount) internal {
        if (recipient == address(0) || amount == 0) revert InvalidInput();
        (bool ok, ) = payable(recipient).call{value: amount}('');
        if (!ok) revert TransferFailed();
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
