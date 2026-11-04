// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { RipplesLiquidityLocks } from "../src/standards/RipplesLiquidityLocks.sol";

interface IAdmitting {
    function allowedLaunchpad(address launchpad) external view returns (bool);
}

/// Deploys the ERC-8463 adapter over Robinhood Chain's Ripples launch lockers
/// (`RipplesLiquidityLocks`): no owner and nothing to configure afterwards; what it reads is the
/// factory list below, fixed in its constructor. Nothing is written to a record: the address is read
/// back from the broadcast and recorded by hand, as every record here is.
///
/// The lists are complete for the four hooks as of block 102,945,234 (2026-11-01). A locker can
/// exist only if a hook registered its launch, a hook registers only for a launchpad its owner
/// allowed, and the `LaunchpadSet` events of the four hooks name exactly the sixteen factories
/// below, every one of them still allowed. A factory deployed after that needs a new adapter.
/// The launch counts in the comments are the hooks' `LaunchRegistered` events at that block.
///
///   RIPPLES_STANDARDS_REPLACE=true  required when the record already names the adapter
///   ALLOW_MAINNET_DEPLOY=true       required to broadcast
contract DeployRipplesStandards is Script {
    string internal constant DEPLOYMENTS = "./deployments.json";
    uint256 internal constant RH_MAINNET = 4663;

    /// Robinhood Chain's Ripples hooks. Every launch's pool is keyed to one of them.
    address internal constant LAUNCH_HOOK = 0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4;
    address internal constant QUOTE_FEE_HOOK_0916 = 0x5Df831cbb133191E06a9088AEb98b0C5Fa1beacC;
    address internal constant QUOTE_FEE_HOOK = 0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC;
    address internal constant CREATOR_TAX_SHARE_HOOK = 0xC759358c6b68085b2D7Ed71DE137f47766F36AcC;

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address locks);
    error RecordUnreadable(string key);
    error NotAdmitted(address factory, address hook);

    function run() external returns (RipplesLiquidityLocks locks) {
        return deploy(vm.envOr("RIPPLES_STANDARDS_REPLACE", false));
    }

    function deploy(bool replace) public returns (RipplesLiquidityLocks locks) {
        if (block.chainid != RH_MAINNET) revert UnsupportedChain(block.chainid);
        if (!replace) refuseRecorded(vm.readFile(DEPLOYMENTS));
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }
        if (broadcasting) checkAdmitted();
        vm.startBroadcast();
        locks = new RipplesLiquidityLocks(launchFactories());
        vm.stopBroadcast();
        console2.log("chainId", block.chainid);
        console2.log("ripplesLiquidityLocks", address(locks));
    }

    /// Read back before anything is sent: every factory on the list is still admitted on the hook
    /// the list pairs it with, so the adapter cannot be bound to a factory the hooks turned away.
    function checkAdmitted() public view {
        address[] memory factories = launchFactories();
        for (uint256 i; i < factories.length; ++i) {
            address hook = hookOfFactory(i);
            if (!IAdmitting(hook).allowedLaunchpad(factories[i])) revert NotAdmitted(factories[i], hook);
        }
    }

    /// Locks are indexed on one adapter, so a second one would split them; a record value that does
    /// not read as an address is refused rather than taken as absent.
    function refuseRecorded(string memory record) public view {
        string memory key = ".robinhoodMainnet.ripplesLiquidityLocks";
        if (!vm.keyExistsJson(record, key)) return;
        try vm.parseJsonAddress(record, key) returns (address recorded) {
            if (recorded != address(0)) revert AlreadyRecorded(recorded);
        } catch {
            revert RecordUnreadable(key);
        }
    }

    /// Every factory that deploys launch lockers on Robinhood Chain, grouped by hook, in the order
    /// each hook admitted them. Each one answers `isFromFactory(locker)` for the lockers it
    /// deployed. The names in backticks are the keys `apps/web/lib/evm/deployments.ts` records
    /// them under.
    function launchFactories() public pure returns (address[] memory factories) {
        factories = new address[](16);
        // On LAUNCH_HOOK, the parity generation.
        // TokenLaunchFactory, first parity deploy (`legacyTokenLaunchFactories[0]`). 3 launches.
        factories[0] = 0xF028b278fE0b3EE72104902a4456a10a2E7Bd541;
        // TokenLaunchFactory, second parity deploy (`legacyTokenLaunchFactories[1]`), $RIPPLES'
        // factory. 2 launches, $RIPPLES graduated.
        factories[1] = 0x149eB358fF19056c0952577fb248C7f7c861eCaF;
        // TokenLaunchFactory, round six (`tokenLaunchFactory`). 6 launches.
        factories[2] = 0xE89C1b33B6C2505414667bE7E5084774a72150e1;
        // FundedTokenLaunchFactory, the first bridged Crosscurrent's market factory (block
        // 68789047, `earlierBridgedCrosscurrents[1]`). 1 launch.
        factories[3] = 0xbd3AE5229bbB346DDB113930A925bb73A4E2762d;
        // FundedTokenLaunchFactory, the v3 bridged Crosscurrent's market factory
        // (`earlierBridgedCrosscurrents[0]`). 2 launches.
        factories[4] = 0xF64d6f50f884eFeC402063cEDd648A8E70fb50Df;
        // FundedTokenLaunchFactory, the v4 bridged Crosscurrent's market factory (2026-09-25,
        // `bridgedCrosscurrent.marketFactory`). 6 launches.
        factories[5] = 0x00c36776E5D3e9d0a825521C8e7231c5E10450b3;
        // On QUOTE_FEE_HOOK_0916.
        // QuoteFeeFactory, the 2026-09-16 quote-fee generation (`legacyQuoteFeeGenerations[0]`).
        // 28 launches, 1 graduated.
        factories[6] = 0x33C7445d8D2f1EAB28ac5ad94B66C8b46645D5C4;
        // On QUOTE_FEE_HOOK, the headroom hook every launch since 2026-09-28 opens on.
        // QuoteFeeFactory, headroom release (`quoteFeeFactory`). 6 launches, 1 graduated.
        factories[7] = 0x66112C2c987eD7A366715bD28CCc0DF629813206;
        // QuoteFeeFactory, the Founders window (`foundersFactory`), $ZENI's factory. 14 launches,
        // $ZENI graduated.
        factories[8] = 0x1C4032F557621D3b77E11748706BEfd26F3b6ef4;
        // EtherLaunchFactory, the ether generation (`etherFactory`). No launches.
        factories[9] = 0xF7653D220Ea47d17b88A99CbEB112cAfF2B335e7;
        // EtherLaunchFactory, the ether generation's Founders factory (`etherFoundersFactory`).
        // 1 launch.
        factories[10] = 0x0b8fDb549E2e5881997Ac98293AC0429393E9151;
        // EtherLaunchFactory with a salt on every create (`etherVanityFactory`). No launches.
        factories[11] = 0xb5B8179F6a881c67d938f66Fa767A08421d7AAB9;
        // EtherLaunchFactory, salted Founders (`etherVanityFoundersFactory`), the factory the site
        // creates on and $BIRDS' factory. 21 launches, none graduated.
        factories[12] = 0x085c4932d0A5e1B2D86318738427928e9D574a05;
        // TweetLinkedLaunchFactory, custom-art tweet launches (`tweetLinkedFactory`). No launches.
        factories[13] = 0x40591E5B56C4aCc263B819DCE6A3b7A669d63679;
        // On CREATOR_TAX_SHARE_HOOK.
        // StockTweetLinkedLaunchFactory, stock-quoted tweet launches (`tweetStockLinkedFactory`).
        // No launches.
        factories[14] = 0xF9318D1eA3437eF3866b63d3eE380e0e333AeA16;
        // MultiStockTweetLinkedLaunchFactory (`tweetMultiStockLinkedFactory`). No launches.
        factories[15] = 0x3e612439899524E296a4D002D5C8d0D4be82D1a2;
    }

    /// The hook each factory above registers on, in the same order.
    function hookOfFactory(uint256 index) public pure returns (address) {
        if (index < 6) return LAUNCH_HOOK;
        if (index == 6) return QUOTE_FEE_HOOK_0916;
        if (index < 14) return QUOTE_FEE_HOOK;
        return CREATOR_TAX_SHARE_HOOK;
    }

    /// Every Ripples hook on Robinhood Chain, oldest first.
    function hooks() public pure returns (address[] memory list) {
        list = new address[](4);
        // LaunchHook (2026-09-07), the parity generation. $RIPPLES and $KOI trade here.
        list[0] = LAUNCH_HOOK;
        // QuoteFeeHook (2026-09-16), retired for new launches on 2026-09-28.
        list[1] = QUOTE_FEE_HOOK_0916;
        // QuoteFeeHook (2026-09-28), the headroom hook: quote-fee, Founders and ether launches.
        list[2] = QUOTE_FEE_HOOK;
        // CreatorTaxShareHook (2026-10-10), stock-quoted tweet launches.
        list[3] = CREATOR_TAX_SHARE_HOOK;
    }
}
