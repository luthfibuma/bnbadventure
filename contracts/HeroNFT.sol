// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC721Upgradeable} from '@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol';
import {EnumerableSet} from '@openzeppelin/contracts/utils/structs/EnumerableSet.sol';
import {Base64} from '@openzeppelin/contracts/utils/Base64.sol';
import {Strings} from '@openzeppelin/contracts/utils/Strings.sol';
import {TownAccess} from './TownAccess.sol';

contract HeroNFT is TownAccess, ERC721Upgradeable {
    bytes32 public environment;
    bool public returnsOpen;
    mapping(uint256 => uint64) public cycle;
    string public imageBaseURI;

    using EnumerableSet for EnumerableSet.UintSet;
    mapping(address => EnumerableSet.UintSet) private heldHeroes;

    struct Portrait {
        uint32 templateId;
        uint16 tier;
    }

    mapping(uint256 => Portrait) private portraits;

    // Payment closes this long before the mint deadline so a paid order always has time to mint.
    uint256 public constant FEE_MINT_WINDOW = 45 minutes;
    mapping(bytes32 => bool) public withdrawalFeePaid;
    // Orders keep the price they were quoted, so the last price stays payable for a while.
    uint256 public constant PREVIOUS_FEE_WINDOW = 20 minutes;
    uint256 public withdrawalFee;
    uint256 public previousWithdrawalFee;
    uint256 public previousFeeDeadline;

    function tokensOfOwner(
        address holder,
        uint256 offset,
        uint256 limit
    ) external view returns (uint256[] memory ids, uint256 total) {
        if (limit == 0 || limit > 100) revert InvalidInput();
        EnumerableSet.UintSet storage held = heldHeroes[holder];
        total = held.length();
        if (offset >= total) return (new uint256[](0), total);
        uint256 end = total - offset > limit ? offset + limit : total;
        ids = held.values(offset, end);
    }

    function approve(address to, uint256 tokenId) public override whenOperational {
        super.approve(to, tokenId);
    }

    function setApprovalForAll(address delegate, bool approved) public override whenOperational {
        super.setApprovalForAll(delegate, approved);
    }

    function _update(
        address to,
        uint256 tokenId,
        address auth
    ) internal override whenOperational returns (address from) {
        from = super._update(to, tokenId, auth);
        if (to != from) {
            if (from != address(0)) heldHeroes[from].remove(tokenId);
            if (to != address(0)) heldHeroes[to].add(tokenId);
        }
    }

    event EnvironmentChanged(bytes32 indexed environment, bool returnsOpen);
    event ImageBaseURIChanged(string uri);
    event HeroWithdrawn(
        bytes32 indexed orderId,
        uint256 indexed heroId,
        address indexed recipient,
        uint64 cycle,
        bytes32 environment
    );
    event WithdrawalFeeChanged(uint256 previous, uint256 current);
    event WithdrawalFeePaid(bytes32 indexed orderId, address indexed payer, uint256 amount);
    event HeroReturned(
        uint256 indexed heroId,
        address indexed holder,
        uint64 cycle,
        bytes32 indexed environment
    );

    function initialize(
        address admin,
        address executor,
        bytes32 env,
        string calldata uri
    ) external initializer {
        __TownAccess_init(admin, executor);
        __ERC721_init('Adventure Town Hero', 'TOWNHERO');
        _configureEnvironment(env, env != keccak256('cbt'));
        imageBaseURI = uri;
        _setWithdrawalFee(0.001 ether);
    }

    function configureEnvironment(bytes32 env, bool open) external whenOperational onlyOwner {
        if (env != environment || (env == keccak256('cbt') && open)) revert InvalidInput();
        _configureEnvironment(env, open);
    }

    function _configureEnvironment(bytes32 env, bool open) internal {
        if (env == bytes32(0)) revert InvalidInput();
        environment = env;
        returnsOpen = open;
        emit EnvironmentChanged(env, open);
    }

    function setImageBaseURI(string calldata uri) external whenOperational onlyOwner {
        imageBaseURI = uri;
        emit ImageBaseURIChanged(uri);
    }

    function tokenURI(uint256 heroId) public view override returns (string memory) {
        _requireOwned(heroId);
        Portrait memory portrait = portraits[heroId];
        bytes memory json = abi.encodePacked(
            '{"name":"#',
            Strings.toString(heroId),
            '","image":"',
            Strings.escapeJSON(imageBaseURI),
            Strings.toString(portrait.templateId),
            '.png","attributes":[{"trait_type":"Quality","value":',
            Strings.toString(portrait.tier),
            '}]}'
        );
        return string.concat('data:application/json;base64,', Base64.encode(json));
    }

    function setWithdrawalFee(uint256 fee) external whenOperational onlyOwner {
        _setWithdrawalFee(fee);
    }

    function _setWithdrawalFee(uint256 fee) internal {
        if (fee == 0 || fee == withdrawalFee) revert InvalidInput();
        emit WithdrawalFeeChanged(withdrawalFee, fee);
        previousWithdrawalFee = withdrawalFee;
        previousFeeDeadline = block.timestamp + PREVIOUS_FEE_WINDOW;
        withdrawalFee = fee;
    }

    /// @notice Funds the minting wallet's gas for one withdrawal order; nothing stays here.
    /// The first 8 bytes of an order id are its mint deadline. The server decides whether an order
    /// may mint, so minting does not require a payment here.
    function payWithdrawalFee(bytes32 orderId) external payable whenOperational nonReentrant {
        if (
            msg.value == 0 ||
            (msg.value != withdrawalFee &&
                (msg.value != previousWithdrawalFee || block.timestamp > previousFeeDeadline))
        ) revert InvalidInput();
        if (block.timestamp + FEE_MINT_WINDOW >= uint64(bytes8(orderId))) revert Expired();
        if (withdrawalFeePaid[orderId] || processed(orderId)) revert AlreadyProcessed();
        withdrawalFeePaid[orderId] = true;
        emit WithdrawalFeePaid(orderId, msg.sender, msg.value);
        _pay(operator(), msg.value);
    }

    function mintForWithdrawal(
        bytes32 orderId,
        uint256 heroId,
        address recipient,
        uint64 expectedCycle,
        uint64 deadline,
        bytes32 env,
        uint32 templateId,
        uint16 tier
    ) external onlyOperator nonReentrant {
        _checkDeadline(orderId, deadline);
        if (
            environment == keccak256('cbt') ||
            env != environment ||
            heroId == 0 ||
            cycle[heroId] != expectedCycle
        ) revert InvalidInput();
        if (templateId == 0 || tier == 0) revert InvalidInput();
        Portrait storage portrait = portraits[heroId];
        if (expectedCycle == 0) {
            portrait.templateId = templateId;
            portrait.tier = tier;
        } else if (portrait.templateId != templateId || portrait.tier != tier)
            revert InvalidInput();
        _consume(orderId);
        uint64 next = expectedCycle + 1;
        cycle[heroId] = next;
        emit HeroWithdrawn(orderId, heroId, recipient, next, env);
        _safeMint(recipient, heroId);
    }

    function returnToGame(uint256 heroId, uint64 expectedCycle, bytes32 env) external nonReentrant {
        if (!returnsOpen || env != environment || cycle[heroId] != expectedCycle)
            revert InvalidInput();
        if (ownerOf(heroId) != msg.sender) revert Unauthorized();
        _burn(heroId);
        emit HeroReturned(heroId, msg.sender, expectedCycle, env);
    }
}
