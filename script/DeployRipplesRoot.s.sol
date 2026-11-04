// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { RepayFirstPayeeFactory } from "../src/credit/RepayFirstPayeeFactory.sol";
import { IPriorsRootPool, RipplesRoot } from "../src/credit/RipplesRoot.sol";

/// Deploys Ripples' root on Priors' credit pool, on Robinhood Chain. The root registers its own
/// ERC-8004 identity in its constructor and enrolls it on the pool with its first funding, which is
/// a transfer the owner makes afterwards (`fund`), never part of this script. It is owned by Ripples'
/// Safe from the constructor, and the Safe alone opens lines, so nothing here is configured after the
/// broadcast. The record is written by hand (`ripplesRoot`, `ripplesRootId`).
///
///   ALLOW_MAINNET_DEPLOY=true   required to broadcast
///   RIPPLES_ROOT_REPLACE=true   required when the record already names a root
contract DeployRipplesRoot is Script {
    uint256 internal constant RH_MAINNET = 4663;
    string internal constant DEPLOYMENTS = "./deployments.json";

    /// Priors' `CreditPoolV2` (github.com/priors-agents/priors, deployments/4663.v2.json).
    address internal constant POOL = 0x281210097f0de7A8FB6F87310AF0f089c9C8DE21;
    /// The registration file the root's identity points at, inline so it cannot go missing.
    string internal constant ROOT_URI =
        "data:application/json;base64,eyJ0eXBlIjoiaHR0cHM6Ly9laXBzLmV0aGVyZXVtLm9yZy9FSVBTL2VpcC04MDA0I3JlZ2lzdHJhdGlvbi12MSIsIm5hbWUiOiJSaXBwbGVzIiwiZGVzY3JpcHRpb24iOiJSaXBwbGVzIGJhY2tzIFByaW9ycyBjcmVkaXQgbGluZXMgZm9yIGFnZW50cyB3aG9zZSBSaXBwbGVzIG1hcmtldCByZXBheXMgdGhlIGxpbmUgZmlyc3QuIiwiaW1hZ2UiOiJodHRwczovL3JpcHBsZXMucnVuL2ljb24ucG5nIiwic2VydmljZXMiOlt7Im5hbWUiOiJ3ZWIiLCJlbmRwb2ludCI6Imh0dHBzOi8vcmlwcGxlcy5ydW4ifV19";

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address root);
    error ChainDisagrees(string what);

    function run() external returns (RipplesRoot) {
        return deploy();
    }

    function deploy() public returns (RipplesRoot root) {
        if (block.chainid != RH_MAINNET) revert UnsupportedChain(block.chainid);
        string memory record = vm.readFile(DEPLOYMENTS);
        // A recorded root is replaced only when asked: the new one takes the hooks the record names
        // today, the fee-liquidity hook among them, and the old one is retired by its owner afterwards.
        if (
            vm.keyExistsJson(record, ".robinhoodMainnet.ripplesRoot")
                && !vm.envOr("RIPPLES_ROOT_REPLACE", false)
        ) {
            revert AlreadyRecorded(vm.parseJsonAddress(record, ".robinhoodMainnet.ripplesRoot"));
        }
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }

        address safe = vm.parseJsonAddress(record, ".robinhoodMainnet.owner");
        RepayFirstPayeeFactory payees = RepayFirstPayeeFactory(
            vm.parseJsonAddress(record, ".robinhoodMainnet.repayFirstPayeeFactory")
        );
        // Every Ripples hook a token market on this chain is registered on: the fee-liquidity hook
        // (the generation new launches use), the quote-fee hook (which the ether generation shares),
        // the creator tax share hook, and the first launch hook.
        address[] memory hooks = new address[](4);
        hooks[0] = vm.parseJsonAddress(record, ".robinhoodMainnet.feeLiquidityHook");
        hooks[1] = vm.parseJsonAddress(record, ".robinhoodMainnet.quoteFeeHook");
        hooks[2] = vm.parseJsonAddress(record, ".robinhoodMainnet.creatorTaxShareHook");
        hooks[3] = vm.parseJsonAddress(record, ".robinhoodMainnet.launchHook");
        if (safe.code.length == 0) revert ChainDisagrees("owner is not a contract");
        for (uint256 i; i < hooks.length; ++i) {
            if (hooks[i].code.length == 0) revert ChainDisagrees("hook has no code");
        }

        vm.startBroadcast();
        root = new RipplesRoot(IPriorsRootPool(POOL), payees, hooks, ROOT_URI, safe);
        vm.stopBroadcast();

        console2.log("chainId", block.chainid);
        console2.log("ripplesRoot", address(root));
        console2.log("ripplesRootId", root.ROOT_ID());
        console2.log("owner", root.owner());
        console2.log("rootCodehash");
        console2.logBytes32(address(root).codehash);
    }
}
