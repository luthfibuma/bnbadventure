// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {EIP712Upgradeable} from '@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol';
import {ECDSA} from '@openzeppelin/contracts/utils/cryptography/ECDSA.sol';
import {TownAccess} from './TownAccess.sol';

interface IRevenueCollector {
    function environment() external view returns (bytes32);

    function collect(bytes32 orderId) external payable;
}

/// @notice Takes every quoted purchase. RevenueTreasury keeps the books: each sale is
/// forwarded to collect(), which splits it, enforces the sales end and carryover state
/// and emits DrawRevenueAllocated.
contract DrawCheckout is TownAccess, EIP712Upgradeable {
    bytes32 private constant DRAW_TYPEHASH = keccak256(
        'Draw(bytes32 orderId,address payer,bytes32 environment,uint8 quantity,uint256 amount,uint64 deadline,uint64 signerEpoch)'
    );
    // A separate quote type so hero draw and pet egg quotes cannot pay for each other.
    bytes32 private constant PET_EGGS_TYPEHASH = keccak256(
        'PetEggs(bytes32 orderId,address payer,bytes32 environment,uint8 quantity,uint256 amount,uint64 deadline,uint64 signerEpoch)'
    );
    uint256 public constant DRAW_PRICE = 0.01 ether;
    uint256 public constant PET_EGG_PRICE = 0.1 ether;
    uint256 public constant PET_EGG_SUPPLY = 1000;
    uint256 public constant PET_EGG_MAX_PER_ORDER = 10;

    struct QuoteSigner {
        uint64 epoch;
        bool enabled;
    }

    IRevenueCollector public treasury;
    bytes32 public environment;
    uint256 public petEggsSold;
    mapping(address => QuoteSigner) public quoteSigners;

    event QuoteSignerChanged(address indexed signer, uint64 epoch, bool enabled);
    event DrawPaid(
        bytes32 indexed orderId,
        address indexed payer,
        uint8 quantity,
        uint256 amount,
        bytes32 indexed environment
    );
    event PetEggsPaid(
        bytes32 indexed orderId,
        address indexed payer,
        uint8 quantity,
        uint256 amount,
        bytes32 indexed environment
    );

    function initialize(address admin, address revenueTreasury) external initializer {
        __TownAccess_init(admin, admin);
        __EIP712_init('AdventureTownDraw', '2');
        if (revenueTreasury.code.length == 0) revert InvalidInput();
        treasury = IRevenueCollector(revenueTreasury);
        environment = treasury.environment();
        if (environment == 0) revert InvalidInput();
    }

    function setQuoteSigner(address signer, bool enabled) external onlyOwner {
        QuoteSigner storage state = quoteSigners[signer];
        if (signer == address(0) || signer == operator() || state.enabled == enabled)
            revert InvalidInput();
        state.enabled = enabled;
        state.epoch++;
        emit QuoteSignerChanged(signer, state.epoch, enabled);
    }

    function _setOperator(address executor) internal override {
        if (quoteSigners[executor].enabled) revert InvalidInput();
        super._setOperator(executor);
    }

    function payDraw(
        bytes32 orderId,
        uint8 quantity,
        uint64 deadline,
        uint64 signerEpoch,
        bytes calldata signature
    ) external payable whenOperational nonReentrant {
        if (block.timestamp >= deadline) revert Expired();
        if (
            (quantity != 1 && quantity != 5 && quantity != 10) ||
            msg.value != uint256(quantity) * DRAW_PRICE
        ) revert InvalidInput();
        _checkQuote(DRAW_TYPEHASH, orderId, quantity, deadline, signerEpoch, signature);
        _consume(orderId);
        emit DrawPaid(orderId, msg.sender, quantity, msg.value, environment);
        treasury.collect{value: msg.value}(orderId);
    }

    /// @notice Buys 1-10 unhatched pet eggs; the supply is capped across every order.
    function payPetEggs(
        bytes32 orderId,
        uint8 quantity,
        uint64 deadline,
        uint64 signerEpoch,
        bytes calldata signature
    ) external payable whenOperational nonReentrant {
        if (block.timestamp >= deadline) revert Expired();
        if (
            quantity == 0 ||
            quantity > PET_EGG_MAX_PER_ORDER ||
            petEggsSold + quantity > PET_EGG_SUPPLY ||
            msg.value != uint256(quantity) * PET_EGG_PRICE
        ) revert InvalidInput();
        _checkQuote(PET_EGGS_TYPEHASH, orderId, quantity, deadline, signerEpoch, signature);
        _consume(orderId);
        petEggsSold += quantity;
        emit PetEggsPaid(orderId, msg.sender, quantity, msg.value, environment);
        treasury.collect{value: msg.value}(orderId);
    }

    function _checkQuote(
        bytes32 typehash,
        bytes32 orderId,
        uint256 quantity,
        uint64 deadline,
        uint64 signerEpoch,
        bytes calldata signature
    ) private view {
        bytes32 structHash = keccak256(
            abi.encode(
                typehash,
                orderId,
                msg.sender,
                environment,
                quantity,
                msg.value,
                deadline,
                signerEpoch
            )
        );
        QuoteSigner storage signer = quoteSigners[
            ECDSA.recover(_hashTypedDataV4(structHash), signature)
        ];
        if (!signer.enabled || signer.epoch != signerEpoch) revert Unauthorized();
    }
}
