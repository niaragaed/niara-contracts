// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RedeploySettlementForkBase} from "./RedeploySettlementForkBase.sol";

/// @notice The NiaraSettlement redeploy rehearsed on a fork of Robinhood Chain testnet
/// (46630). Skipped unless the fork is that chain:
///
///   forge test --match-path test/fork/RedeploySettlementRobinhood.t.sol --fork-url robinhood_testnet -vvv
contract RedeploySettlementRobinhoodForkTest is RedeploySettlementForkBase {
    function forkChainId() internal pure override returns (uint256) {
        return 46630;
    }
}
