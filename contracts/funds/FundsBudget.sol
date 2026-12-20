// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Each budget owns its counters. Policy changes never erase consumed amounts.
library FundsBudget {
    error InvalidPolicy();
    error BudgetExceeded();
    error BudgetNotInitialized();

    struct Policy {
        uint32 startSecond;
        uint32 endSecond;
        uint256 dailyLimit;
        uint256 rollingLimit;
    }

    struct Bucket {
        uint64 hour;
        uint256 amount;
    }

    struct State {
        bool active;
        bool paused;
        uint64 epoch;
        uint64 nextEpoch;
        uint64 pendingEpoch;
        uint64 effectiveDay;
        bytes32 migrationCheckpoint;
        Policy current;
        Policy pending;
        Bucket[25] buckets;
    }

    function businessDay() internal view returns (uint64) {
        return uint64((block.timestamp + 8 hours) / 1 days);
    }

    function validate(Policy memory p) internal pure {
        if (
            p.startSecond >= p.endSecond ||
            p.endSecond > 1 days ||
            p.dailyLimit == 0 ||
            p.rollingLimit == 0
        ) revert InvalidPolicy();
    }

    function initialize(
        State storage s,
        Policy calldata p,
        Bucket[] calldata history,
        bytes32 checkpoint
    ) public {
        if (s.active || checkpoint == 0 || history.length > 25) revert InvalidPolicy();
        validate(p);
        uint64 hour = uint64(block.timestamp / 1 hours);
        for (uint256 i; i < history.length; ++i) {
            Bucket calldata b = history[i];
            if (
                b.hour > hour ||
                hour - b.hour > 24 ||
                b.amount == 0 ||
                (i != 0 && history[i - 1].hour >= b.hour)
            ) revert InvalidPolicy();
            s.buckets[b.hour % 25] = b;
        }
        s.current = p;
        s.active = true;
        s.paused = true;
        s.epoch = 1;
        s.nextEpoch = 1;
        s.migrationCheckpoint = checkpoint;
    }

    function policy(State storage s) public view returns (Policy memory p, uint64 epoch) {
        if (!s.active) revert BudgetNotInitialized();
        if (s.pendingEpoch != 0 && businessDay() >= s.effectiveDay)
            return (s.pending, s.pendingEpoch);
        return (s.current, s.epoch);
    }

    function configure(
        State storage s,
        Policy calldata p,
        uint64 effectiveDay
    ) public returns (uint64 epoch) {
        validate(p);
        (Policy memory current, uint64 currentEpoch) = policy(s);
        s.current = current;
        s.epoch = currentEpoch;
        if (s.pendingEpoch != 0 && businessDay() >= s.effectiveDay) {
            delete s.pendingEpoch;
            delete s.effectiveDay;
        }
        epoch = ++s.nextEpoch;
        if (effectiveDay == businessDay()) {
            if (
                p.startSecond < current.startSecond ||
                p.endSecond > current.endSecond ||
                p.dailyLimit > current.dailyLimit ||
                p.rollingLimit > current.rollingLimit
            ) revert InvalidPolicy();
            s.current = p;
            s.epoch = epoch;
            // An immediate reduction also cancels any previously scheduled expansion.
            delete s.pendingEpoch;
            delete s.effectiveDay;
        } else {
            if (effectiveDay < businessDay() + 1) revert InvalidPolicy();
            s.pending = p;
            s.pendingEpoch = epoch;
            s.effectiveDay = effectiveDay;
        }
    }

    function usage(State storage s) public view returns (uint256 daily, uint256 rolling) {
        uint256 hour = block.timestamp / 1 hours;
        uint256 firstDayHour = uint256(businessDay()) * 24 - 8;
        for (uint256 i; i < 25; ++i) {
            Bucket storage b = s.buckets[i];
            if (b.hour <= hour && hour - b.hour <= 24) {
                rolling += b.amount;
                if (b.hour >= firstDayHour) daily += b.amount;
            }
        }
    }

    function remaining(State storage s) public view returns (uint256 amount) {
        (Policy memory p, ) = policy(s);
        if (s.paused) return 0;
        (uint256 daily, uint256 rolling) = usage(s);
        if (daily >= p.dailyLimit || rolling >= p.rollingLimit) return 0;
        uint256 dayLeft = p.dailyLimit - daily;
        uint256 rollingLeft = p.rollingLimit - rolling;
        return dayLeft < rollingLeft ? dayLeft : rollingLeft;
    }

    function consume(State storage s, uint256 amount) public {
        if (!s.active || s.paused || amount > remaining(s)) revert BudgetExceeded();
        if (amount == 0) return;
        uint64 hour = uint64(block.timestamp / 1 hours);
        Bucket storage b = s.buckets[hour % 25];
        if (b.hour != hour) {
            b.hour = hour;
            b.amount = 0;
        }
        b.amount += amount;
    }
}
