// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RedeploySettlementForkBase} from "./RedeploySettlementForkBase.sol";

/// @notice The NiaraSettlement redeploy rehearsed on a fork of Tempo testnet, Moderato
/// (42431). Skipped unless the fork is that chain:
///
///   forge test --match-path test/fork/RedeploySettlementTempo.t.sol --fork-url tempo_testnet -vvv
contract RedeploySettlementTempoForkTest is RedeploySettlementForkBase {
    function forkChainId() internal pure override returns (uint256) {
        return 42431;
    }
}
