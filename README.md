# BNB Adventure

BNB Adventure is an on-chain adventure town game on BNB Smart Chain. Players recruit heroes, build their town, trade on the in-game market, and can withdraw heroes to their own wallets as NFTs.

This repository contains selected core smart contracts of the game.

## Contracts

| Contract | Purpose |
| --- | --- |
| [HeroNFT](contracts/HeroNFT.sol) | ERC-721 heroes. Minted when a hero is withdrawn from the game and burned when it returns. |
| [DrawCheckout](contracts/DrawCheckout.sol) | Hero draw and pet egg purchases in BNB, verified with EIP-712 signed quotes. |
| [RevenueTreasury](contracts/RevenueTreasury.sol) | Splits revenue between the prize pool, treasury, project and events, and settles it daily. |
| [EmergencyStop](contracts/EmergencyStop.sol) | Shared emergency pause switch. |
| [TownAccess](contracts/TownAccess.sol) | Shared base for access control, replay protection and upgrades. |
| [funds/](contracts/funds) | Approval and budget modules used by the treasury. |

## How it fits together

```mermaid
flowchart LR
    Player -->|Draws and pet eggs| DrawCheckout
    DrawCheckout -->|Sales revenue| RevenueTreasury
    RevenueTreasury --> Pool[Prize pool]
    RevenueTreasury --> Treasury
    RevenueTreasury --> Project
    RevenueTreasury --> Events
    HeroNFT <-->|Hero withdrawal and return| Player
```

## Security design

- Event spending needs two separate signed approvals: review and funding.
- Event spending and daily settlement have daily and rolling budgets.
- Each order can be processed only once.
- The core contracts use the UUPS upgrade pattern; upgrades are restricted to the owner.

## Built with

Solidity 0.8.28 and OpenZeppelin Contracts 5.4.0 (including the upgradeable package).

## License

MIT
