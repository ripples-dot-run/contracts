// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { FeeLiquidityDualFillFactory } from "../src/ether/FeeLiquidityDualFillFactory.sol";
import {
    FeeLiquidityLinkedDualFillFactory
} from "../src/ether/FeeLiquidityLinkedDualFillFactory.sol";
import { IQuoteRegistry } from "../src/interfaces/IQuoteRegistry.sol";

interface IFeeLiquidityFillLaunchFactoryReads {
    function launchHook() external view returns (address);
    function quoteRegistry() external view returns (address);
    function QUOTE() external view returns (address);
    function MAX_CREATOR_FEE_BPS() external view returns (uint96);
}

/// Mirrors `DeployEtherDualFills` for the fee-liquidity generation: deploys its two Dual Fill
/// factories, token and combined, bound to the launch factory the record names as
/// `feeLiquidityFactory`. Fills on them escrow the chain's own ETH and open markets on the
/// fee-liquidity registry's ETH row, so the script holds the chain to that: the launch factory is
/// on the record's `feeLiquidityHook` and `feeLiquidityRegistry` and settles in ETH, the ETH row
/// has the shape the fill terms mirror (standalone reserve two fifths of the target, one reserve
/// for both shapes), and both fill factories hold a launch's creator share to the launch
/// factory's own ceiling.
///
///   DUAL_FILL_KEEPER               the opener's address; default the record's `dualFillKeeper`,
///                                  so the running opener opens these fills too
///   ALLOW_MAINNET_DEPLOY=true      required to broadcast on 4663
///
/// The record is written by hand after the addresses are read back, as every record here is.
contract DeployFeeLiquidityDualFills is Script {
    struct Settings {
        address launchFactory;
        address hook;
        address registry;
        address keeper;
    }

    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    string internal constant DEPLOYMENTS = "./deployments.json";

    error UnsupportedChain(uint256 chainId);
    error NotRecorded(string field);
    error MainnetNotAuthorized();
    error NoCodeAt(address target);
    error WiringMismatch(string field, address recorded, address answered);
    error CreatorFeeCeilingMismatch(uint96 held, uint96 launchFactory);
    error KeeperRequired();
    error KeeperIsAContract(address keeper);
    error RowUnsupported();

    function entryFor(uint256 chainId) public pure returns (string memory) {
        if (chainId == RH_MAINNET) return "robinhoodMainnet";
        if (chainId == RH_TESTNET) return "robinhoodTestnet";
        revert UnsupportedChain(chainId);
    }

    function preflight() public view virtual returns (Settings memory c) {
        string memory entry = entryFor(block.chainid);
        string memory record = vm.readFile(DEPLOYMENTS);
        c.launchFactory = _recorded(record, entry, _launchFactoryKey());
        c.hook = _recorded(record, entry, "feeLiquidityHook");
        c.registry = _recorded(record, entry, "feeLiquidityRegistry");
        c.keeper = vm.envOr("DUAL_FILL_KEEPER", address(0));
        if (c.keeper == address(0)) c.keeper = _recorded(record, entry, "dualFillKeeper");
        return _validate(c);
    }

    function _validate(Settings memory c) internal view returns (Settings memory) {
        if (c.launchFactory.code.length == 0) revert NoCodeAt(c.launchFactory);
        IFeeLiquidityFillLaunchFactoryReads launchFactory =
            IFeeLiquidityFillLaunchFactoryReads(c.launchFactory);
        _matches("launchHook", c.hook, launchFactory.launchHook());
        _matches("quoteRegistry", c.registry, launchFactory.quoteRegistry());
        _matches("QUOTE", address(0), launchFactory.QUOTE());
        if (!IQuoteRegistry(c.registry).approvedQuote(address(0))) revert RowUnsupported();
        IQuoteRegistry.QuoteEconomics memory e =
            IQuoteRegistry(c.registry).quoteEconomics(address(0));
        if (
            e.decimals != 18 || e.standalonePhantomQuote * 5 != e.graduationThreshold * 2
                || e.phantomQuote != e.standalonePhantomQuote
        ) revert RowUnsupported();
        if (c.keeper == address(0)) revert KeeperRequired();
        if (c.keeper.code.length != 0) revert KeeperIsAContract(c.keeper);
        return c;
    }

    function run()
        public
        virtual
        returns (FeeLiquidityDualFillFactory fills, FeeLiquidityLinkedDualFillFactory linkedFills)
    {
        Settings memory c = preflight();
        if (
            block.chainid == RH_MAINNET && vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)
        ) revert MainnetNotAuthorized();
        vm.startBroadcast();
        fills = new FeeLiquidityDualFillFactory(c.launchFactory, c.keeper);
        linkedFills = new FeeLiquidityLinkedDualFillFactory(c.launchFactory, c.keeper);
        vm.stopBroadcast();
        _checkCeiling(c.launchFactory, fills.MAX_CREATOR_FEE_BPS());
        _checkCeiling(c.launchFactory, linkedFills.MAX_CREATOR_FEE_BPS());
        console2.log("chainId", block.chainid);
        console2.log("feeLiquidityDualFillFactory", address(fills));
        console2.log("feeLiquidityLinkedDualFillFactory", address(linkedFills));
        console2.log("launchFactory", fills.LAUNCH_FACTORY());
        console2.log("keeper", fills.KEEPER());
        console2.log("deployBlock", block.number);
        console2.log("fillsCodehash");
        console2.logBytes32(address(fills).codehash);
        console2.log("linkedFillsCodehash");
        console2.logBytes32(address(linkedFills).codehash);
    }

    /// A fill factory holds a launch's creator share to its own constant, which has to be the
    /// launch factory's: a lower one refuses launches the launch factory takes, a higher one takes
    /// deposits for launches it refuses. Read off the factories the simulation just deployed, so a
    /// mismatch stops the run before anything is broadcast.
    function _checkCeiling(address launchFactory, uint96 held) internal view {
        uint96 ceiling = IFeeLiquidityFillLaunchFactoryReads(launchFactory).MAX_CREATOR_FEE_BPS();
        if (held != ceiling) revert CreatorFeeCeilingMismatch(held, ceiling);
    }

    /// The record key of the launch factory the pair is bound to.
    function _launchFactoryKey() internal pure virtual returns (string memory) {
        return "feeLiquidityFactory";
    }

    function _matches(string memory field, address recorded, address answered) private pure {
        if (recorded != answered) revert WiringMismatch(field, recorded, answered);
    }

    /// A field the entry does not carry is refused by name: every rail before this generation's
    /// first deploy has no `feeLiquidityFactory`, and the script has nothing to bind to there.
    function _recorded(string memory record, string memory entry, string memory field)
        internal
        view
        returns (address)
    {
        string memory key = string.concat(".", entry, ".", field);
        if (!vm.keyExistsJson(record, key)) revert NotRecorded(field);
        return vm.parseJsonAddress(record, key);
    }
}
