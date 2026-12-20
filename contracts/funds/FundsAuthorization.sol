// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA} from '@openzeppelin/contracts/utils/cryptography/ECDSA.sol';
import {MessageHashUtils} from '@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol';
import {BudgetControl} from './BudgetControl.sol';
import {FundsBudget} from './FundsBudget.sol';

abstract contract FundsAuthorization is BudgetControl {
    using FundsBudget for FundsBudget.State;

    struct FundingPermit {
        bytes32 reviewDigest;
        bytes32 approvalId;
        uint64 windowId;
        uint64 notBefore;
        uint64 notAfter;
        uint64 policyEpoch;
        uint64 fundingSignerEpoch;
    }

    struct Authorization {
        uint64 reviewSignerEpoch;
        uint256 reviewIndex;
        uint256 fundingIndex;
        FundingPermit permit;
        bytes reviewSignature;
        bytes fundingSignature;
    }

    struct ControlAuthorization {
        bytes32 logicalId;
        uint8 operation;
        uint64 minReviewRevision;
        uint64 signerEpoch;
        uint256 nonce;
        address signer;
    }

    /// @custom:storage-location erc7201:town.storage.FundsAuthorization
    struct AuthorizationStorage {
        bytes32 environment;
        bytes32 deploymentId;
        address reviewer;
        address funder;
        uint64 reviewerEpoch;
        uint64 funderEpoch;
        mapping(bytes32 => bool) cancelled;
        mapping(bytes32 => uint64) revisionFloor;
        mapping(bytes32 => bool) usedControlNonce;
        mapping(bytes32 => bytes32) approvalDigests;
    }

    bytes32 private constant DOMAIN_TYPEHASH = keccak256(
        'EIP712Domain(string name,string version,uint256 chainId,address verifyingContract,bytes32 salt)'
    );
    bytes32 private constant CANCEL_TYPEHASH = keccak256(
        'Cancel(bytes32 logicalId,uint8 operation,uint64 minReviewRevision,uint64 signerEpoch,uint256 nonce,address signer)'
    );
    bytes32 private constant INVALIDATE_TYPEHASH = keccak256(
        'InvalidateReview(bytes32 logicalId,uint8 operation,uint64 minReviewRevision,uint64 signerEpoch,uint256 nonce,address signer)'
    );

    event FundsRolesChanged(
        address reviewer,
        address funder,
        uint64 reviewerEpoch,
        uint64 funderEpoch
    );
    event FundsDomainInitialized(bytes32 environment, bytes32 deploymentId);
    event OrderCancelled(bytes32 indexed logicalId, uint8 operation);
    event ReviewInvalidated(bytes32 indexed logicalId, uint64 minReviewRevision);
    event FundingConsumed(
        bytes32 indexed logicalId,
        bytes32 indexed approvalId,
        bytes32 fundingDigest
    );

    function _authorization() private pure returns (AuthorizationStorage storage s) {
        bytes32 slot =
            keccak256(abi.encode(uint256(keccak256('town.storage.FundsAuthorization')) - 1)) &
                ~bytes32(uint256(255));
        assembly {
            s.slot := slot
        }
    }

    /// @dev Only enables V2 while the global stop is active. Local execution starts paused.
    function initializeFundsV2(
        bytes32 environment_,
        bytes32 deploymentId_,
        address reviewer,
        address funder,
        FundsBudget.Policy calldata policy,
        FundsBudget.Bucket[] calldata history,
        bytes32 checkpoint
    ) external onlyOwner reinitializer(2) {
        if (environment_ == 0 || deploymentId_ == 0) revert InvalidInput();
        _checkFundsEnvironment(environment_);
        _initializeBudget(policy, history, checkpoint);
        AuthorizationStorage storage s = _authorization();
        s.environment = environment_;
        s.deploymentId = deploymentId_;
        _setFundsRoles(reviewer, funder);
        emit FundsDomainInitialized(environment_, deploymentId_);
    }

    function _checkFundsEnvironment(bytes32) internal view virtual {}

    function fundsDomain()
        public
        view
        returns (bytes32 environment_, bytes32 deploymentId_, bytes32 domainSeparator)
    {
        AuthorizationStorage storage s = _authorization();
        environment_ = s.environment;
        deploymentId_ = s.deploymentId;
        domainSeparator = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256('AdventureTownFunds'),
                keccak256('2'),
                block.chainid,
                address(this),
                keccak256(abi.encode(environment_, deploymentId_))
            )
        );
    }

    function _fundsDigest(bytes32 structHash) internal view returns (bytes32) {
        (, , bytes32 domainSeparator) = fundsDomain();
        return MessageHashUtils.toTypedDataHash(domainSeparator, structHash);
    }

    // This release supports EOA approval keys. The locked OZ SignatureChecker
    // requires Cancun, whereas this chain build deliberately targets Shanghai.
    function _validSignature(
        address signer,
        bytes32 digest,
        bytes calldata signature
    ) private view returns (bool) {
        (address recovered, ECDSA.RecoverError err, ) = ECDSA.tryRecover(digest, signature);
        return signer.code.length == 0 && err == ECDSA.RecoverError.NoError && recovered == signer;
    }

    function fundsRoles()
        external
        view
        returns (address reviewer, address funder, uint64 reviewerEpoch, uint64 funderEpoch)
    {
        AuthorizationStorage storage s = _authorization();
        return (s.reviewer, s.funder, s.reviewerEpoch, s.funderEpoch);
    }

    function setFundsRoles(address reviewer, address funder) external onlyOwner {
        if (!fundsV2Active()) revert InvalidInput();
        _setFundsRoles(reviewer, funder);
    }

    function _setFundsRoles(address reviewer, address funder) private {
        if (
            reviewer == address(0) ||
            funder == address(0) ||
            reviewer.code.length != 0 ||
            funder.code.length != 0 ||
            reviewer == funder ||
            reviewer == operator() ||
            funder == operator()
        ) revert InvalidInput();
        AuthorizationStorage storage s = _authorization();
        s.reviewer = reviewer;
        s.funder = funder;
        // Even re-authorizing the same addresses revokes all previously issued generations.
        ++s.reviewerEpoch;
        ++s.funderEpoch;
        emit FundsRolesChanged(reviewer, funder, s.reviewerEpoch, s.funderEpoch);
    }

    function _setOperator(address executor) internal virtual override {
        AuthorizationStorage storage s = _authorization();
        if (executor != address(0) && (executor == s.reviewer || executor == s.funder))
            revert InvalidInput();
        super._setOperator(executor);
    }

    function cancelled(bytes32 logicalId) public view returns (bool) {
        return _authorization().cancelled[logicalId];
    }

    function minReviewRevision(bytes32 logicalId) public view returns (uint64) {
        return _authorization().revisionFloor[logicalId];
    }

    function _validOperation(uint8 operation) internal pure virtual returns (bool);

    function _authorizeFunds(
        bytes32 logicalId,
        uint64 revision,
        bytes32 reviewDigest,
        bytes32 fundingDigest,
        Authorization calldata auth
    ) internal {
        AuthorizationStorage storage s = _authorization();
        if (
            !fundsV2Active() ||
            fundsPaused() ||
            logicalId == 0 ||
            revision == 0 ||
            cancelled(logicalId) ||
            revision < minReviewRevision(logicalId)
        ) revert InvalidInput();
        if (processed(logicalId)) revert AlreadyProcessed();
        FundingPermit calldata p = auth.permit;
        (FundsBudget.Policy memory policy, uint64 epoch) = fundsPolicy();
        uint64 day = FundsBudget.businessDay();
        uint256 start = uint256(day) * 1 days - 8 hours + policy.startSecond;
        uint256 end = uint256(day) * 1 days - 8 hours + policy.endSecond;
        if (
            p.approvalId == 0 ||
            p.reviewDigest != reviewDigest ||
            p.policyEpoch != epoch ||
            p.windowId != day ||
            p.notBefore < start ||
            p.notAfter > end ||
            p.notBefore >= p.notAfter ||
            block.timestamp < p.notBefore ||
            block.timestamp >= p.notAfter
        ) revert InvalidInput();
        if (
            auth.reviewSignerEpoch != s.reviewerEpoch ||
            p.fundingSignerEpoch != s.funderEpoch ||
            !_validSignature(s.reviewer, reviewDigest, auth.reviewSignature) ||
            !_validSignature(s.funder, fundingDigest, auth.fundingSignature)
        ) revert Unauthorized();
        bytes32 previous = s.approvalDigests[p.approvalId];
        if (previous != 0 && previous != fundingDigest) revert InvalidInput();
        s.approvalDigests[p.approvalId] = fundingDigest;
        _consume(logicalId);
        emit FundingConsumed(logicalId, p.approvalId, fundingDigest);
    }

    function hashControl(
        ControlAuthorization calldata c,
        bool invalidate
    ) public view returns (bytes32) {
        return
            _fundsDigest(
                keccak256(
                    abi.encode(
                        invalidate ? INVALIDATE_TYPEHASH : CANCEL_TYPEHASH,
                        c.logicalId,
                        c.operation,
                        c.minReviewRevision,
                        c.signerEpoch,
                        c.nonce,
                        c.signer
                    )
                )
            );
    }

    function _authorizeControl(
        ControlAuthorization calldata c,
        bytes calldata signature,
        bool invalidate
    ) private {
        AuthorizationStorage storage s = _authorization();
        if (
            !fundsV2Active() ||
            c.logicalId == 0 ||
            !_validOperation(c.operation) ||
            processed(c.logicalId) ||
            cancelled(c.logicalId)
        ) revert InvalidInput();
        if (msg.sender != operator() && msg.sender != owner() && msg.sender != s.reviewer)
            revert Unauthorized();
        if ((c.signer != owner() && c.signer != s.reviewer) || c.signerEpoch != s.reviewerEpoch)
            revert Unauthorized();
        if (msg.sender != c.signer || signature.length != 0) {
            if (!_validSignature(c.signer, hashControl(c, invalidate), signature))
                revert Unauthorized();
        }
        bytes32 nonceKey = keccak256(abi.encode(c.signer, c.signerEpoch, c.nonce));
        if (s.usedControlNonce[nonceKey]) revert AlreadyProcessed();
        s.usedControlNonce[nonceKey] = true;
    }

    /// @dev Deliberately callable during either global or local pause. Never transfers value.
    function cancelOrder(ControlAuthorization calldata c, bytes calldata signature) external {
        _cancelOrder(c, signature);
    }

    function _cancelOrder(ControlAuthorization calldata c, bytes calldata signature) internal {
        if (c.minReviewRevision != 0) revert InvalidInput();
        _authorizeControl(c, signature, false);
        _authorization().cancelled[c.logicalId] = true;
        emit OrderCancelled(c.logicalId, c.operation);
    }

    function invalidateReview(ControlAuthorization calldata c, bytes calldata signature) external {
        if (c.minReviewRevision <= minReviewRevision(c.logicalId)) revert InvalidInput();
        _authorizeControl(c, signature, true);
        _authorization().revisionFloor[c.logicalId] = c.minReviewRevision;
        emit ReviewInvalidated(c.logicalId, c.minReviewRevision);
    }
}
