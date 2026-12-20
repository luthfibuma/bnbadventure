// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TownAccess, IEmergencyStop} from '../TownAccess.sol';
import {FundsBudget} from './FundsBudget.sol';

abstract contract BudgetControl is TownAccess {
    using FundsBudget for FundsBudget.State;

    /// @custom:storage-location erc7201:town.storage.FundsBudget
    struct BudgetStorage {
        FundsBudget.State budget;
    }

    function _budget() internal pure returns (FundsBudget.State storage s) {
        bytes32 slot =
            keccak256(abi.encode(uint256(keccak256('town.storage.FundsBudget')) - 1)) &
                ~bytes32(uint256(255));
        assembly {
            s.slot := slot
        }
    }

    event FundsPolicyConfigured(
        uint64 indexed epoch,
        uint64 effectiveDay,
        FundsBudget.Policy policy
    );
    event FundsPaused(bool paused);
    event FundsBudgetInitialized(
        bytes32 indexed checkpoint,
        uint256 dailyUsed,
        uint256 rollingUsed
    );

    function fundsV2Active() public view returns (bool) {
        return _budget().active;
    }

    function fundsPaused() public view returns (bool) {
        return _budget().paused;
    }

    function fundsPolicy() public view returns (FundsBudget.Policy memory policy, uint64 epoch) {
        return _budget().policy();
    }

    function pendingFundsPolicy()
        external
        view
        returns (FundsBudget.Policy memory policy, uint64 epoch, uint64 effectiveDay)
    {
        FundsBudget.State storage s = _budget();
        return (s.pending, s.pendingEpoch, s.effectiveDay);
    }

    function fundsPolicyHash() public view returns (bytes32) {
        (FundsBudget.Policy memory p, uint64 epoch) = fundsPolicy();
        return keccak256(abi.encode(block.chainid, address(this), p, epoch));
    }

    function budgetUsage() external view returns (uint256 daily, uint256 rolling) {
        return _budget().usage();
    }

    function budgetRemaining() public view returns (uint256) {
        return _budget().remaining();
    }

    function migrationCheckpoint() external view returns (bytes32) {
        return _budget().migrationCheckpoint;
    }

    function configureFundsPolicy(
        FundsBudget.Policy calldata p,
        uint64 effectiveDay
    ) external onlyOwner {
        uint64 epoch = _budget().configure(p, effectiveDay);
        emit FundsPolicyConfigured(epoch, effectiveDay, p);
    }

    function setFundsPaused(bool paused) external onlyOwner {
        if (!fundsV2Active()) revert InvalidInput();
        _budget().paused = paused;
        emit FundsPaused(paused);
    }

    function _initializeBudget(
        FundsBudget.Policy calldata p,
        FundsBudget.Bucket[] calldata history,
        bytes32 checkpoint
    ) internal {
        if (!IEmergencyStop(pauseController()).paused()) revert InvalidInput();
        _budget().initialize(p, history, checkpoint);
        (uint256 daily, uint256 rolling) = _budget().usage();
        emit FundsBudgetInitialized(checkpoint, daily, rolling);
        emit FundsPolicyConfigured(1, FundsBudget.businessDay(), p);
        emit FundsPaused(true);
    }
}
