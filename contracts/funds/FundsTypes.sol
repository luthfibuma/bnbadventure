// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FundsAuthorization} from './FundsAuthorization.sol';

library FundsTypes {
    error InvalidBatch();

    struct Payment {
        bytes32 logicalOrderId;
        uint8 operation;
        uint64 orderVersion;
        address recipient;
        uint256 grossWei;
        uint256 feeWei;
        uint256 netWei;
        bytes32 evidenceHash;
        uint64 reviewRevision;
    }

    struct EventAllocation {
        bytes32 activityId;
        bytes32 activityManifestHash;
        bytes32 subBatchId;
        bytes32 logicalAllocationId;
        bytes32 beneficiariesHash;
        uint256 amountWei;
        bytes32 evidenceHash;
        uint64 reviewRevision;
    }

    bytes32 private constant PAYMENT = keccak256(
        'Payment(bytes32 logicalOrderId,uint8 operation,uint64 orderVersion,address recipient,uint256 grossWei,uint256 feeWei,uint256 netWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );
    bytes32 private constant PAYMENT_REVIEW = keccak256(
        'PaymentReview(Payment[] items,uint64 reviewSignerEpoch)Payment(bytes32 logicalOrderId,uint8 operation,uint64 orderVersion,address recipient,uint256 grossWei,uint256 feeWei,uint256 netWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );
    bytes32 private constant PAYMENT_FUNDING = keccak256(
        'PaymentFunding(Payment[] items,bytes32 reviewDigest,bytes32 approvalId,uint64 windowId,uint64 notBefore,uint64 notAfter,uint64 policyEpoch,uint64 fundingSignerEpoch)Payment(bytes32 logicalOrderId,uint8 operation,uint64 orderVersion,address recipient,uint256 grossWei,uint256 feeWei,uint256 netWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );
    bytes32 private constant EVENT = keccak256(
        'EventAllocation(bytes32 activityId,bytes32 activityManifestHash,bytes32 subBatchId,bytes32 logicalAllocationId,bytes32 beneficiariesHash,uint256 amountWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );
    bytes32 private constant EVENT_REVIEW = keccak256(
        'EventReview(EventAllocation[] items,uint64 reviewSignerEpoch)EventAllocation(bytes32 activityId,bytes32 activityManifestHash,bytes32 subBatchId,bytes32 logicalAllocationId,bytes32 beneficiariesHash,uint256 amountWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );
    bytes32 private constant EVENT_FUNDING = keccak256(
        'EventFunding(EventAllocation[] items,bytes32 reviewDigest,bytes32 approvalId,uint64 windowId,uint64 notBefore,uint64 notAfter,uint64 policyEpoch,uint64 fundingSignerEpoch)EventAllocation(bytes32 activityId,bytes32 activityManifestHash,bytes32 subBatchId,bytes32 logicalAllocationId,bytes32 beneficiariesHash,uint256 amountWei,bytes32 evidenceHash,uint64 reviewRevision)'
    );

    function paymentHashes(
        Payment[] calldata items
    ) internal pure returns (bytes32[] memory hashes) {
        if (items.length == 0 || items.length > 32) revert InvalidBatch();
        hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            if (
                items[i].logicalOrderId == 0 ||
                (i != 0 && items[i - 1].logicalOrderId >= items[i].logicalOrderId)
            ) revert InvalidBatch();
            hashes[i] = keccak256(abi.encode(PAYMENT, items[i]));
        }
    }

    function eventHashes(
        EventAllocation[] calldata items
    ) internal pure returns (bytes32[] memory hashes) {
        if (items.length == 0 || items.length > 32) revert InvalidBatch();
        hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            if (
                items[i].logicalAllocationId == 0 ||
                (i != 0 && items[i - 1].logicalAllocationId >= items[i].logicalAllocationId)
            ) revert InvalidBatch();
            hashes[i] = keccak256(abi.encode(EVENT, items[i]));
        }
    }

    function reviewHash(
        bytes32[] memory hashes,
        uint64 epoch,
        bool eventAllocation
    ) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    eventAllocation ? EVENT_REVIEW : PAYMENT_REVIEW,
                    keccak256(abi.encodePacked(hashes)),
                    epoch
                )
            );
    }

    function fundingHash(
        bytes32[] memory hashes,
        FundsAuthorization.FundingPermit calldata p,
        bool eventAllocation
    ) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    eventAllocation ? EVENT_FUNDING : PAYMENT_FUNDING,
                    keccak256(abi.encodePacked(hashes)),
                    p
                )
            );
    }

    /// @dev Both lists are already ordered by logical ID. Hash equality binds all leaf fields.
    function validateSubset(
        bytes32[] memory review,
        bytes32[] memory funding,
        uint256 reviewIndex,
        uint256 fundingIndex
    ) internal pure {
        if (
            reviewIndex >= review.length ||
            fundingIndex >= funding.length ||
            review[reviewIndex] != funding[fundingIndex]
        ) revert InvalidBatch();
        uint256 cursor;
        for (uint256 i; i < funding.length; ++i) {
            while (cursor < review.length && review[cursor] != funding[i]) ++cursor;
            if (cursor == review.length) revert InvalidBatch();
            ++cursor;
        }
    }
}
