// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from '@openzeppelin/contracts/access/Ownable.sol';
import {Pausable} from '@openzeppelin/contracts/utils/Pausable.sol';

contract EmergencyStop is Ownable, Pausable {
    constructor(address admin) Ownable(admin) {}

    function setPaused(bool shouldPause) external onlyOwner {
        if (shouldPause) _pause();
        else _unpause();
    }
}
