// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RedeploySettlementForkBase} from "./RedeploySettlementForkBase.sol";

/// @notice The NiaraSettlement redeploy rehearsed on a fork of Base Sepolia (84532). Skipped
/// unless the fork is that chain:
///
///   forge test --match-path test/fork/RedeploySettlementBaseSepolia.t.sol --fork-url base_sepolia -vvv
contract RedeploySettlementBaseSepoliaForkTest is RedeploySettlementForkBase {
    function forkChainId() internal pure override returns (uint256) {
        return 84532;
    }
}
