// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {IEmergencyStop} from './TownAccess.sol';
import {FundsAuthorization} from './funds/FundsAuthorization.sol';
import {FundsTypes} from './funds/FundsTypes.sol';
import {FundsBudget} from './funds/FundsBudget.sol';
interface IReserveVault {
    function acceptFunds() external payable;
    function balanceVault() external view returns (address);
    function sendRevenueCarryover(
        address destination,
        bytes32 batchId,
        uint256[4] calldata amounts
    ) external;
}

contract RevenueTreasury is FundsAuthorization {
    using FundsBudget for FundsBudget.State;

    /// @custom:storage-location erc7201:town.storage.RevenueFunds
    struct RevenueFundsStorage {
        FundsBudget.State settlementBudget;
        mapping(bytes32 => bytes32) activityManifests;
        address checkout;
    }

    function _revenueFunds() private pure returns (RevenueFundsStorage storage s) {
        bytes32 slot =
            keccak256(abi.encode(uint256(keccak256('town.storage.RevenueFunds')) - 1)) &
                ~bytes32(uint256(255));
        assembly {
            s.slot := slot
        }
    }

    event EventAllocationConfirmed(
        bytes32 indexed logicalAllocationId,
        bytes32 indexed activityId,
        bytes32 activityManifestHash,
        bytes32 subBatchId,
        bytes32 beneficiariesHash,
        uint256 amountWei,
        bytes32 fundingDigest
    );
    event SettlementBudgetInitialized(bytes32 checkpoint);
    event SettlementPolicyConfigured(uint64 epoch, uint64 effectiveDay, FundsBudget.Policy policy);
    event SettlementPaused(bool paused);
    bytes32 public environment;
    address public reserveVault;
    uint64 public salesEnd;
    uint256[4] public revenueBalances;
    struct Rule {
        uint32 version;
        uint32 effectiveDay;
        uint16[4] shares;
        uint16 grantBps;
        uint256 awardCap;
    }
    Rule[] private rules;
    uint32 public nextSettlementDay;
    uint32 private latestDrawDay;
    // Only sealed periods may fund their award and next-day grant. Later draws
    // are already visible in revenueBalances but remain outside that calculation.
    mapping(uint32 => uint256[2]) private drawPoolAndTreasury;
    uint256 private closedPool;
    uint256 private closedTreasury;
    address public carryoverSource;
    bytes32 public carryoverId;
    bool public carryoverReceived;
    bool public carryoverSent;
    // Retired: quote signers live in DrawCheckout. Kept so deployed treasuries stay upgradeable.
    struct QuoteSigner {
        uint64 epoch;
        bool enabled;
    }

    mapping(address => QuoteSigner) private quoteSigners;

    /// @dev Retired EIP-712 domain of the old in-treasury checkout; left in place, never read.
    /// @custom:storage-location erc7201:openzeppelin.storage.EIP712
    struct RetiredEIP712Storage {
        bytes32 _hashedName;
        bytes32 _hashedVersion;
        string _name;
        string _version;
    }

    event RevenueCarryoverReceived(
        address indexed source,
        bytes32 indexed batchId,
        bytes32 manifestDigest,
        uint256[4] amounts
    );
    event RevenueCarryoverSent(
        address indexed destination,
        bytes32 indexed batchId,
        uint256[4] amounts
    );
    event CarryoverSourceChanged(address indexed source);

    event DrawRevenueAllocated(
        bytes32 indexed orderId,
        uint32 indexed period,
        uint32 indexed version,
        uint256[4] amounts
    );
    event RevenueDaySettled(
        uint32 indexed period,
        uint32 indexed version,
        uint256[4] marketAmounts,
        uint256 awarded,
        uint256 treasuryGrant
    );
    event RevenueRuleScheduled(
        uint32 indexed version,
        uint32 indexed effectiveDay,
        uint16[4] shares,
        uint16 grantBps,
        uint256 awardCap
    );
    event EventRevenueSpent(bytes32 indexed orderId, uint256 amount);
    event SalesEndChanged(uint64 deadline);
    event CheckoutChanged(address indexed checkout);

    function initialize(
        address admin,
        address executor,
        address reserve,
        bytes32 env
    ) external initializer {
        __TownAccess_init(admin, executor);
        if (reserve.code.length == 0 || env == 0) revert InvalidInput();
        reserveVault = reserve;
        environment = env;
        nextSettlementDay = _today();
        uint16[4] memory shares = [uint16(2000), 5000, 2000, 1000];
        rules.push(Rule(1, nextSettlementDay, shares, 1000, 5 ether));
        emit RevenueRuleScheduled(1, nextSettlementDay, shares, 1000, 5 ether);
    }

    function _today() private view returns (uint32) {
        return uint32((block.timestamp + 8 hours) / 1 days);
    }

    function setRevenueRule(
        uint16[4] calldata shares,
        uint16 grantBps,
        uint256 awardCap
    ) external onlyOwner whenOperational {
        if (uint256(shares[0]) + shares[1] + shares[2] + shares[3] != 10000 || grantBps > 10000)
            revert InvalidInput();
        uint32 day = _today() + 1;
        Rule memory r = Rule(rules[rules.length - 1].version + 1, day, shares, grantBps, awardCap);
        if (rules[rules.length - 1].effectiveDay == day) rules[rules.length - 1] = r;
        else rules.push(r);
        emit RevenueRuleScheduled(r.version, day, shares, grantBps, awardCap);
    }

    function ruleForDay(uint32 day) public view returns (Rule memory) {
        uint256 lo;
        uint256 hi = rules.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (rules[mid].effectiveDay <= day) lo = mid + 1;
            else hi = mid;
        }
        if (lo == 0) revert InvalidInput();
        return rules[lo - 1];
    }

    function setSalesEnd(uint64 deadline) external whenOperational onlyOwner {
        salesEnd = deadline;
        emit SalesEndChanged(deadline);
    }

    function setCarryoverSource(address source) external whenOperational onlyOwner {
        if (
            environment != keccak256('production') ||
            carryoverReceived ||
            source.code.length == 0 ||
            RevenueTreasury(source).environment() != keccak256('cbt')
        ) revert InvalidInput();
        carryoverSource = source;
        emit CarryoverSourceChanged(source);
    }

    function sendRevenueCarryover(
        address destination,
        bytes32 batchId
    ) external whenOperational onlyOwner nonReentrant {
        if (
            environment != keccak256('cbt') ||
            salesEnd == 0 ||
            block.timestamp < salesEnd ||
            nextSettlementDay <= (uint256(salesEnd) - 1 + 8 hours) / 1 days ||
            nextSettlementDay <= latestDrawDay ||
            carryoverSent ||
            batchId == 0 ||
            destination.code.length == 0 ||
            RevenueTreasury(destination).environment() != keccak256('production') ||
            RevenueTreasury(destination).carryoverSource() != address(this)
        ) revert InvalidInput();
        uint256[4] memory amounts = revenueBalances;
        if (batchId != keccak256(abi.encode(block.chainid, address(this), destination, amounts)))
            revert InvalidInput();
        carryoverSent = true;
        carryoverId = batchId;
        delete revenueBalances;
        IReserveVault(reserveVault).sendRevenueCarryover(destination, batchId, amounts);
        emit RevenueCarryoverSent(destination, batchId, amounts);
    }

    // Accepts the opening balances carried over from the beta release, once. batchId binds the
    // four amounts to the source contract, this contract and the hash of the handoff manifest.
    function receiveRevenueCarryover(
        bytes32 batchId,
        bytes32 manifestDigest,
        uint256[4] calldata amounts
    ) external payable whenOperational onlyOwner nonReentrant {
        address source = carryoverSource;
        if (
            environment != keccak256('production') ||
            source == address(0) ||
            carryoverReceived ||
            batchId == 0 ||
            manifestDigest == 0 ||
            batchId !=
                keccak256(
                    abi.encode(block.chainid, source, address(this), manifestDigest, amounts)
                ) ||
            msg.value != amounts[0] + amounts[1] + amounts[2] + amounts[3]
        ) revert InvalidInput();
        carryoverReceived = true;
        carryoverId = batchId;
        for (uint256 i; i < 4; ++i) revenueBalances[i] += amounts[i];
        uint256[2] storage opening = drawPoolAndTreasury[_today()];
        opening[0] += amounts[0];
        opening[1] += amounts[1];
        IReserveVault(reserveVault).acceptFunds{value: msg.value}();
        emit RevenueCarryoverReceived(source, batchId, manifestDigest, amounts);
    }

    function checkout() external view returns (address) {
        return _revenueFunds().checkout;
    }

    /// @notice The only contract allowed to book quoted sales into this treasury.
    function setCheckout(address target) external whenOperational onlyOwner {
        if (target.code.length == 0) revert InvalidInput();
        _revenueFunds().checkout = target;
        emit CheckoutChanged(target);
    }

    /// @notice Books one verified sale from DrawCheckout and splits it by the day's rule.
    function collect(bytes32 orderId) external payable whenOperational {
        if (msg.sender != _revenueFunds().checkout) revert Unauthorized();
        if (carryoverSent || (salesEnd != 0 && block.timestamp >= salesEnd)) revert Expired();
        if (msg.value == 0) revert InvalidInput();
        uint32 day = _today();
        latestDrawDay = day;
        Rule memory r = ruleForDay(day);
        uint256[4] memory amounts;
        amounts[0] = (msg.value * r.shares[0]) / 10000;
        amounts[2] = (msg.value * r.shares[2]) / 10000;
        amounts[3] = (msg.value * r.shares[3]) / 10000;
        amounts[1] = msg.value - amounts[0] - amounts[2] - amounts[3];
        for (uint256 i; i < 4; ++i) revenueBalances[i] += amounts[i];
        drawPoolAndTreasury[day][0] += amounts[0];
        drawPoolAndTreasury[day][1] += amounts[1];
        IReserveVault(reserveVault).acceptFunds{value: msg.value}();
        emit DrawRevenueAllocated(orderId, day, r.version, amounts);
    }

    /// @notice Opening balances plus direct receipts for the next unsettled day, excluding market tax.
    function settlementBase()
        external
        view
        returns (uint32 period, uint256 pool, uint256 treasury)
    {
        period = nextSettlementDay;
        uint256[2] storage receipts = drawPoolAndTreasury[period];
        pool = closedPool + receipts[0];
        treasury = closedTreasury + receipts[1];
    }

    function settleRevenueDay(
        uint32 period,
        uint256[4] calldata marketAmounts,
        uint256 awarded,
        uint256 grantBps
    ) external whenOperational onlyOperator {
        if (period < nextSettlementDay) revert AlreadyProcessed();
        if (carryoverSent || period != nextSettlementDay || period >= _today())
            revert InvalidInput();
        Rule memory r = ruleForDay(period);
        bool cbt = environment == keccak256('cbt');
        for (uint256 i; i < 4; ++i) revenueBalances[i] += marketAmounts[i];
        closedPool += drawPoolAndTreasury[period][0] + marketAmounts[0];
        closedTreasury += drawPoolAndTreasury[period][1] + marketAmounts[1];
        // The daily vote picks the rate off-chain; the owner's rule caps it and CBT grants nothing.
        if (
            awarded > closedPool ||
            awarded > r.awardCap ||
            (cbt ? awarded | grantBps != 0 : grantBps > r.grantBps)
        ) revert InvalidInput();
        uint256 grant = (closedTreasury * grantBps) / 10000;
        // This budget measures newly allocated player awards plus treasury grants.
        _revenueFunds().settlementBudget.consume(awarded + grant);
        closedPool = closedPool - awarded + grant;
        closedTreasury -= grant;
        revenueBalances[0] = revenueBalances[0] - awarded + grant;
        revenueBalances[1] -= grant;
        delete drawPoolAndTreasury[period];
        nextSettlementDay = period + 1;
        emit RevenueDaySettled(period, r.version, marketAmounts, awarded, grant);
    }

    function consumeProjectRevenue(uint256 amount) external whenOperational {
        if (msg.sender != IReserveVault(reserveVault).balanceVault()) revert Unauthorized();
        if (carryoverSent || amount == 0 || amount > revenueBalances[2]) revert InvalidInput();
        revenueBalances[2] -= amount;
    }

    function _checkFundsEnvironment(bytes32 environment_) internal view override {
        if (environment != environment_) revert InvalidInput();
    }

    function _validOperation(uint8 operation) internal pure override returns (bool) {
        return operation == 3;
    }

    function hashEventReview(
        FundsTypes.EventAllocation[] calldata items,
        uint64 epoch
    ) external view returns (bytes32) {
        return _fundsDigest(FundsTypes.reviewHash(FundsTypes.eventHashes(items), epoch, true));
    }

    function hashEventFunding(
        FundsTypes.EventAllocation[] calldata items,
        FundingPermit calldata permit
    ) external view returns (bytes32) {
        return _fundsDigest(FundsTypes.fundingHash(FundsTypes.eventHashes(items), permit, true));
    }

    function spendEventRevenueV2(
        FundsTypes.EventAllocation[] calldata reviewItems,
        FundsTypes.EventAllocation[] calldata fundingItems,
        Authorization calldata auth
    ) external onlyOperator whenOperational nonReentrant {
        bytes32[] memory reviewHashes = FundsTypes.eventHashes(reviewItems);
        bytes32[] memory fundingHashes = FundsTypes.eventHashes(fundingItems);
        FundsTypes.validateSubset(reviewHashes, fundingHashes, auth.reviewIndex, auth.fundingIndex);
        FundsTypes.EventAllocation calldata p = fundingItems[auth.fundingIndex];
        if (
            carryoverSent ||
            p.activityId == 0 ||
            p.activityManifestHash == 0 ||
            p.subBatchId == 0 ||
            p.beneficiariesHash == 0 ||
            p.evidenceHash == 0 ||
            p.amountWei == 0 ||
            p.amountWei > revenueBalances[3] ||
            p.logicalAllocationId != keccak256(abi.encode(p.activityId, p.subBatchId))
        ) revert InvalidInput();
        RevenueFundsStorage storage s = _revenueFunds();
        bytes32 manifest = s.activityManifests[p.activityId];
        if (manifest != 0 && manifest != p.activityManifestHash) revert InvalidInput();
        bytes32 fundingDigest = _fundsDigest(
            FundsTypes.fundingHash(fundingHashes, auth.permit, true)
        );
        _authorizeFunds(
            p.logicalAllocationId,
            p.reviewRevision,
            _fundsDigest(FundsTypes.reviewHash(reviewHashes, auth.reviewSignerEpoch, true)),
            fundingDigest,
            auth
        );
        _budget().consume(p.amountWei);
        s.activityManifests[p.activityId] = p.activityManifestHash;
        revenueBalances[3] -= p.amountWei;
        emit EventAllocationConfirmed(
            p.logicalAllocationId,
            p.activityId,
            p.activityManifestHash,
            p.subBatchId,
            p.beneficiariesHash,
            p.amountWei,
            fundingDigest
        );
    }

    function cancelAllocation(ControlAuthorization calldata c, bytes calldata signature) external {
        _cancelOrder(c, signature);
    }

    function initializeSettlementBudgetV2(
        FundsBudget.Policy calldata policy,
        FundsBudget.Bucket[] calldata history,
        bytes32 checkpoint
    ) external onlyOwner {
        if (!IEmergencyStop(pauseController()).paused()) revert InvalidInput();
        _revenueFunds().settlementBudget.initialize(policy, history, checkpoint);
        emit SettlementBudgetInitialized(checkpoint);
    }

    function settlementPolicy()
        external
        view
        returns (FundsBudget.Policy memory policy, uint64 epoch)
    {
        return _revenueFunds().settlementBudget.policy();
    }

    function settlementBudgetUsage() external view returns (uint256 daily, uint256 rolling) {
        return _revenueFunds().settlementBudget.usage();
    }

    function settlementBudgetStatus() external view returns (bool active, bool paused) {
        FundsBudget.State storage s = _revenueFunds().settlementBudget;
        return (s.active, s.paused);
    }

    function setSettlementPaused(bool paused) external onlyOwner {
        FundsBudget.State storage s = _revenueFunds().settlementBudget;
        if (!s.active) revert InvalidInput();
        s.paused = paused;
        emit SettlementPaused(paused);
    }

    function configureSettlementPolicy(
        FundsBudget.Policy calldata p,
        uint64 effectiveDay
    ) external onlyOwner {
        uint64 epoch = _revenueFunds().settlementBudget.configure(p, effectiveDay);
        emit SettlementPolicyConfigured(epoch, effectiveDay, p);
    }
}
