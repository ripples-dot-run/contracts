// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPriorsPool } from "../src/credit/IPriorsPool.sol";
import { IUniswapV3PoolLike } from "../src/credit/IUniswapV3PoolLike.sol";
import { PriorsCreditor } from "../src/credit/PriorsCreditor.sol";
import { RepayFirstPayeeFactory } from "../src/credit/RepayFirstPayeeFactory.sol";

/// Deploys the Priors creditor and the repay-first payee factory that pays it first, on Robinhood
/// Chain, where Priors' credit pool lives. Neither has an owner or a setting: the creditor is bound
/// to the pool, WETH and one Uniswap v3 pool by its constructor, and the factory to the creditor,
/// the canonical ERC-8004 registry and the registry's ERC-8217 adapter. The addresses below are
/// read back from the chain before anything is sent, and the record is written by hand after the
/// broadcast (`priorsCreditor`, `repayFirstPayeeFactory`, `repayFirstPayeeImplementation`).
///
///   PRIORS_CREDIT_REPLACE=true  required when the record already names a payee factory
///   ALLOW_MAINNET_DEPLOY=true   required to broadcast
contract DeployPriorsCredit is Script {
    uint256 internal constant RH_MAINNET = 4663;
    string internal constant DEPLOYMENTS = "./deployments.json";

    /// Priors' `CreditPoolV2` (github.com/priors-agents/priors, deployments/4663.v2.json).
    address internal constant POOL = 0x281210097f0de7A8FB6F87310AF0f089c9C8DE21;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    /// The canonical ERC-8004 identity registry and the ERC-8217 adapter on it.
    address internal constant REGISTRY = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    address internal constant ADAPTER = 0x000000009d62675362a58911e3f32FEcf46F5E18;
    /// Uniswap v3 WETH/USDG at 0.01% from the factory 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA,
    /// the deepest WETH/USDG pool on the chain (2026-11-01: 3,728 WETH and 2.52M USDG, observation
    /// cardinality 10,816, a 30-minute average readable).
    address internal constant SWAP_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address factory);
    error RecordUnreadable(string key);
    error ChainDisagrees(string what);

    function run() external returns (PriorsCreditor, RepayFirstPayeeFactory) {
        return deploy(vm.envOr("PRIORS_CREDIT_REPLACE", false));
    }

    function deploy(bool replace)
        public
        returns (PriorsCreditor creditor, RepayFirstPayeeFactory payees)
    {
        if (block.chainid != RH_MAINNET) revert UnsupportedChain(block.chainid);
        if (!replace) refuseRecorded(vm.readFile(DEPLOYMENTS));
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) revert MainnetNotAuthorized();
        checkChain();

        vm.startBroadcast();
        creditor = new PriorsCreditor(IPriorsPool(POOL), IERC20(WETH), IUniswapV3PoolLike(SWAP_POOL));
        payees = new RepayFirstPayeeFactory(REGISTRY, address(creditor), WETH, ADAPTER);
        vm.stopBroadcast();

        console2.log("chainId", block.chainid);
        console2.log("priorsCreditor", address(creditor));
        console2.log("repayFirstPayeeFactory", address(payees));
        console2.log("repayFirstPayeeImplementation", payees.IMPLEMENTATION());
        console2.log("creditorCodehash");
        console2.logBytes32(address(creditor).codehash);
        console2.log("factoryCodehash");
        console2.logBytes32(address(payees).codehash);
    }

    /// The pins above, read back from the chain: a pool that lends someone else's dollar, or a swap
    /// pool that is not WETH against it, would bind the creditor to the wrong market for good.
    function checkChain() public view {
        if (IPriorsPool(POOL).usdg() != USDG) revert ChainDisagrees("pool usdg");
        if (IPriorsPool(POOL).registry() != REGISTRY) revert ChainDisagrees("pool registry");
        if (IUniswapV3PoolLike(SWAP_POOL).token0() != WETH) revert ChainDisagrees("swap token0");
        if (IUniswapV3PoolLike(SWAP_POOL).token1() != USDG) revert ChainDisagrees("swap token1");
        if (IUniswapV3PoolLike(SWAP_POOL).fee() != 100) revert ChainDisagrees("swap fee");
        if (ADAPTER.code.length == 0) revert ChainDisagrees("adapter");
    }

    /// Payees are addressed by their factory, so a second factory names a different payee for
    /// every agent, and a launch routed to the first would no longer be found from the record.
    function refuseRecorded(string memory record) public view {
        string memory key = ".robinhoodMainnet.repayFirstPayeeFactory";
        if (!vm.keyExistsJson(record, key)) return;
        try vm.parseJsonAddress(record, key) returns (address recorded) {
            if (recorded != address(0)) revert AlreadyRecorded(recorded);
        } catch {
            // A value that does not parse as an address is refused rather than taken as absent.
            revert RecordUnreadable(key);
        }
    }
}
