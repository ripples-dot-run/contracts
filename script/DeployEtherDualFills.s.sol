// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { EtherDualFillFactory } from "../src/ether/EtherDualFillFactory.sol";
import { EtherLinkedDualFillFactory } from "../src/ether/EtherLinkedDualFillFactory.sol";
import { IQuoteRegistry } from "../src/interfaces/IQuoteRegistry.sol";

interface IEtherFillLaunchFactoryReads {
    function launchHook() external view returns (address);
    function quoteRegistry() external view returns (address);
    function QUOTE() external view returns (address);
}

/// Deploys the two Dual Fill factories of the ether generation, token and combined, bound to the
/// ether launch factory the record names. Fills on them escrow the chain's own ETH and open
/// markets on the registry's ETH row, so the script holds the chain to that: the launch factory
/// is on the record's hook and registry and settles in ETH, and the ETH row has the shape the
/// fill terms mirror (standalone reserve two fifths of the target, one reserve for both shapes).
///
///   ETHER_DUAL_FILL_TOKEN_FACTORY  the launch factory; default the record's salted Founders
///                                  factory (`etherVanityFoundersFactory`), else `etherFoundersFactory`
///   DUAL_FILL_KEEPER               the opener's address; default the record's `dualFillKeeper`,
///                                  so the running opener opens these fills too
///   ALLOW_MAINNET_DEPLOY=true      required to broadcast on 4663
///
/// The record is written by hand after the addresses are read back, as every record here is.
contract DeployEtherDualFills is Script {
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
    error MainnetNotAuthorized();
    error NoCodeAt(address target);
    error WiringMismatch(string field, address recorded, address answered);
    error KeeperRequired();
    error KeeperIsAContract(address keeper);
    error RowUnsupported();

    function entryFor(uint256 chainId) public pure returns (string memory) {
        if (chainId == RH_MAINNET) return "robinhoodMainnet";
        if (chainId == RH_TESTNET) return "robinhoodTestnet";
        revert UnsupportedChain(chainId);
    }

    function preflight() public view returns (Settings memory c) {
        string memory entry = entryFor(block.chainid);
        string memory record = vm.readFile(DEPLOYMENTS);
        c.launchFactory = vm.envOr("ETHER_DUAL_FILL_TOKEN_FACTORY", address(0));
        if (c.launchFactory == address(0)) {
            string memory salted = string.concat(".", entry, ".etherVanityFoundersFactory");
            c.launchFactory = vm.keyExistsJson(record, salted)
                ? vm.parseJsonAddress(record, salted)
                : _recorded(record, entry, "etherFoundersFactory");
        }
        c.hook = _recorded(record, entry, "quoteFeeHook");
        c.registry = _recorded(record, entry, "etherRegistry");
        c.keeper = vm.envOr("DUAL_FILL_KEEPER", address(0));
        if (c.keeper == address(0)) c.keeper = _recorded(record, entry, "dualFillKeeper");
        return _validate(c);
    }

    function _validate(Settings memory c) internal view returns (Settings memory) {
        if (c.launchFactory.code.length == 0) revert NoCodeAt(c.launchFactory);
        IEtherFillLaunchFactoryReads launchFactory = IEtherFillLaunchFactoryReads(c.launchFactory);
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
        external
        returns (EtherDualFillFactory fills, EtherLinkedDualFillFactory linkedFills)
    {
        Settings memory c = preflight();
        if (
            block.chainid == RH_MAINNET && vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)
        ) revert MainnetNotAuthorized();
        vm.startBroadcast();
        fills = new EtherDualFillFactory(c.launchFactory, c.keeper);
        linkedFills = new EtherLinkedDualFillFactory(c.launchFactory, c.keeper);
        vm.stopBroadcast();
        console2.log("chainId", block.chainid);
        console2.log("etherDualFillFactory", address(fills));
        console2.log("etherLinkedDualFillFactory", address(linkedFills));
        console2.log("launchFactory", fills.LAUNCH_FACTORY());
        console2.log("keeper", fills.KEEPER());
        console2.log("deployBlock", block.number);
        console2.log("fillsCodehash");
        console2.logBytes32(address(fills).codehash);
        console2.log("linkedFillsCodehash");
        console2.logBytes32(address(linkedFills).codehash);
    }

    function _matches(string memory field, address recorded, address answered) private pure {
        if (recorded != answered) revert WiringMismatch(field, recorded, answered);
    }

    function _recorded(string memory record, string memory entry, string memory field)
        private
        pure
        returns (address)
    {
        return vm.parseJsonAddress(record, string.concat(".", entry, ".", field));
    }
}
