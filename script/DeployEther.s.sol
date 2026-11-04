// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { PositionManagerWiring } from "./PositionManagerWiring.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { EtherFeeRouter } from "../src/ether/EtherFeeRouter.sol";
import { EtherLaunchFactory } from "../src/ether/EtherLaunchFactory.sol";
import { EtherLaunchRouter } from "../src/ether/EtherLaunchRouter.sol";
import { EtherQuoteRegistry } from "../src/ether/EtherQuoteRegistry.sol";
import { QuoteFeeHook } from "../src/hook/QuoteFeeHook.sol";
import { ILaunchHook } from "../src/hook/interfaces/ILaunchHook.sol";
import { IAllowanceTransfer } from "../src/interfaces/IAllowanceTransfer.sol";
import { IQuoteRegistry } from "../src/interfaces/IQuoteRegistry.sol";

/// Open the ether generation: `EtherLaunchFactory` on the live `QuoteFeeHook`, its
/// `EtherFeeRouter` treasury, the `EtherLaunchRouter`, and an `EtherQuoteRegistry` whose native
/// row opens a launch at the standard (1.68 ETH of market cap) and graduates it at Pons's multiple
/// (the target 2.5 times the reserve). `docs/plans/2026-10-02-ether-generation.md`.
///
/// Run it once per factory: the standard one (`CREATOR_FEE_SHARE_BPS` 0, router at 7,000) and
/// the founders one (3,000 and 10,000), the second run reusing the first's registry and launch
/// router through `EXISTING_REGISTRY` and `EXISTING_LAUNCH_ROUTER`.
///
///   Environment:
///     POOL_MANAGER          the v4 PoolManager. Defaults to the network record's `poolManager`.
///     QUOTE_FEE_HOOK        the live hook the factory registers on. Defaults to the record's
///                           `quoteFeeHook`. Its owner admits the factory with `setLaunchpad`.
///     WETH                  the wrapped coin the fee router's buyback leg is paid in. Defaults
///                           to the record's `weth`.
///     PERMIT2               for the launch router's ERC-20 inputs. Defaults to the canonical.
///     EXISTING_FEE_ROUTER   a router to reuse as the treasury; absent, a fresh one from
///                           BUYBACK / SAFE / GUARDIAN and BURN_SHARE_BPS (default 7,000).
///     EXISTING_LAUNCH_ROUTER a launch router to reuse; absent, a fresh one.
///     EXISTING_REGISTRY     a registry to reuse; absent, a fresh one with the native row.
///     PLATFORM_SIGNER       the factory's platform signer.
///     FACTORY_OWNER         who the two-step handoff is opened to. Defaults to the broadcaster.
///     CREATOR_FEE_SHARE_BPS the creator's share of the platform fee. Default 0.
///     LAUNCH_FEE            the launch fee in wei, set before the handoff. Unset keeps the
///                           default (0.0005 ETH); 0 opens a free-launch window.
///     NFT_PROTOCOL_FEE_BPS  the protocol's cut of mints. Unset keeps the default (250).
///     ALLOW_MAINNET_DEPLOY  must be true to broadcast on chain 4663.
///     WRITE_DEPLOYMENTS     false to broadcast without touching the record.
contract DeployEther is Script {
    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    address internal constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint160 internal constant HOOK_FLAGS = 0x2ACC;
    uint160 internal constant HOOK_FLAG_MASK = uint160((1 << 14) - 1);

    /// The standard opening over the supply every launch mints, and Pons's multiple on it.
    /// `ops/economics/open-at-standard-2026-10-02.md` derives the reserve;
    /// `docs/plans/2026-10-02-ether-generation.md` the target.
    uint256 internal constant NATIVE_RESERVE = 1_607_988_732_394_366_198;
    uint256 internal constant NATIVE_TARGET = 4_019_971_830_985_915_495;
    uint256 internal constant NATIVE_MIN_PIECE_PRICE = 1e15;

    error MainnetNotAuthorized();
    error NoCodeAt(address target);
    error DeploymentAddressRequired(string variableName);
    error HookAddressInvalid(address hook);
    error HookPoolManagerMismatch(address hook);
    error HookNotWired();
    error QuoteRegistryNotWired();
    error LaunchpadNotAdmitted();

    struct Rail {
        uint96 creatorFeeShareBps;
        uint256 burnShareBps;
        address existingRegistry;
        address existingFeeRouter;
        address existingLaunchRouter;
        bool setLaunchFee;
        uint256 launchFee;
        bool setNftProtocolFeeBps;
        uint96 nftProtocolFeeBps;
        address weth;
        address poolManager;
        address hook;
        address permit2;
        address buyback;
        address safe;
        address guardian;
        address platformSigner;
        address owner;
        address broadcaster;
    }

    struct Deployed {
        EtherLaunchFactory factory;
        EtherFeeRouter feeRouter;
        EtherLaunchRouter launchRouter;
        EtherQuoteRegistry registry;
    }

    bool internal launchpadAdmitted;

    function run() external returns (Deployed memory d) {
        return deploy(_resolve());
    }

    function deploy(Rail memory r) public returns (Deployed memory d) {
        if (block.chainid == RH_MAINNET && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }
        _describe(r);

        vm.startBroadcast();
        PositionManagerWiring.configure(r.hook, r.poolManager, r.broadcaster);

        d.feeRouter = r.existingFeeRouter != address(0)
            ? EtherFeeRouter(payable(r.existingFeeRouter))
            : new EtherFeeRouter(r.weth, r.buyback, r.safe, r.guardian, r.burnShareBps);

        d.factory = new EtherLaunchFactory(
            r.poolManager,
            address(d.feeRouter),
            r.platformSigner,
            r.broadcaster,
            r.creatorFeeShareBps
        );
        if (r.setLaunchFee) d.factory.setLaunchFee(r.launchFee);
        if (r.setNftProtocolFeeBps) d.factory.setNftProtocolFeeBps(r.nftProtocolFeeBps);
        d.factory.setLaunchHook(r.hook);
        if (QuoteFeeHook(payable(r.hook)).owner() == r.broadcaster) {
            QuoteFeeHook(payable(r.hook)).setLaunchpad(address(d.factory), true);
        }

        d.launchRouter = r.existingLaunchRouter != address(0)
            ? EtherLaunchRouter(payable(r.existingLaunchRouter))
            : new EtherLaunchRouter(
                QuoteFeeHook(payable(r.hook)).POOL_MANAGER(),
                ILaunchHook(r.hook),
                IAllowanceTransfer(r.permit2)
            );

        if (r.existingRegistry != address(0)) {
            d.registry = EtherQuoteRegistry(r.existingRegistry);
        } else {
            d.registry = new EtherQuoteRegistry(r.broadcaster);
            d.registry.approveQuote(address(0), nativeEconomics());
        }
        d.factory.setQuoteRegistry(address(d.registry));

        if (r.owner != r.broadcaster) {
            d.factory.transferOwnership(r.owner);
            if (r.existingRegistry == address(0)) d.registry.transferOwnership(r.owner);
        }

        vm.stopBroadcast();

        _check(d, r);
        _record(d, r);
    }

    /// The native row: the standard opening on both shapes and Pons's multiple to graduation.
    function nativeEconomics() public pure returns (IQuoteRegistry.QuoteEconomics memory e) {
        e.phantomQuote = NATIVE_RESERVE;
        e.standalonePhantomQuote = NATIVE_RESERVE;
        e.graduationThreshold = NATIVE_TARGET;
        e.decimals = 18;
        e.minPriceQuote = NATIVE_MIN_PIECE_PRICE;
    }

    function _resolve() private view returns (Rail memory r) {
        r.broadcaster = tx.origin;
        r.poolManager = vm.envOr("POOL_MANAGER", _recordedAddress("poolManager"));
        r.hook = vm.envOr("QUOTE_FEE_HOOK", _recordedAddress("quoteFeeHook"));
        r.weth = vm.envOr("WETH", _recordedAddress("weth"));
        r.permit2 = vm.envOr("PERMIT2", CANONICAL_PERMIT2);
        r.existingFeeRouter = vm.envOr("EXISTING_FEE_ROUTER", address(0));
        r.existingLaunchRouter = vm.envOr("EXISTING_LAUNCH_ROUTER", address(0));
        r.existingRegistry = vm.envOr("EXISTING_REGISTRY", address(0));
        if (r.existingFeeRouter == address(0)) {
            r.buyback = vm.envAddress("BUYBACK");
            r.safe = vm.envAddress("SAFE");
            r.guardian = vm.envAddress("GUARDIAN");
        }
        r.platformSigner = vm.envAddress("PLATFORM_SIGNER");
        r.owner = vm.envOr("FACTORY_OWNER", r.broadcaster);
        r.creatorFeeShareBps = uint96(vm.envOr("CREATOR_FEE_SHARE_BPS", uint256(0)));
        r.burnShareBps = vm.envOr("BURN_SHARE_BPS", uint256(7_000));
        uint256 launchFee = vm.envOr("LAUNCH_FEE", type(uint256).max);
        r.setLaunchFee = launchFee != type(uint256).max;
        if (r.setLaunchFee) r.launchFee = launchFee;
        uint256 nftFee = vm.envOr("NFT_PROTOCOL_FEE_BPS", type(uint256).max);
        r.setNftProtocolFeeBps = nftFee != type(uint256).max;
        if (r.setNftProtocolFeeBps) r.nftProtocolFeeBps = uint96(nftFee);

        if (r.poolManager == address(0)) revert DeploymentAddressRequired("POOL_MANAGER");
        if (r.hook == address(0)) revert DeploymentAddressRequired("QUOTE_FEE_HOOK");
        if (r.weth == address(0)) revert DeploymentAddressRequired("WETH");
        if (r.poolManager.code.length == 0) revert NoCodeAt(r.poolManager);
        if (r.hook.code.length == 0) revert NoCodeAt(r.hook);
        if (r.weth.code.length == 0) revert NoCodeAt(r.weth);
        if (r.permit2.code.length == 0) revert NoCodeAt(r.permit2);
        if (r.existingFeeRouter != address(0) && r.existingFeeRouter.code.length == 0) {
            revert NoCodeAt(r.existingFeeRouter);
        }
        if (r.existingLaunchRouter != address(0) && r.existingLaunchRouter.code.length == 0) {
            revert NoCodeAt(r.existingLaunchRouter);
        }
        if (r.existingRegistry != address(0) && r.existingRegistry.code.length == 0) {
            revert NoCodeAt(r.existingRegistry);
        }
        if (uint160(r.hook) & HOOK_FLAG_MASK != HOOK_FLAGS) revert HookAddressInvalid(r.hook);
        if (address(QuoteFeeHook(payable(r.hook)).POOL_MANAGER()) != r.poolManager) {
            revert HookPoolManagerMismatch(r.hook);
        }
    }

    function _describe(Rail memory r) private pure {
        console2.log("deploying the ether generation");
        console2.log("  pool manager   ", r.poolManager);
        console2.log("  quote fee hook ", r.hook);
        console2.log("  fee router     ", r.existingFeeRouter == address(0) ? "fresh" : "reused");
        console2.log("  launch router  ", r.existingLaunchRouter == address(0) ? "fresh" : "reused");
        console2.log("  registry       ", r.existingRegistry == address(0) ? "fresh" : "reused");
        console2.log("  platform signer", r.platformSigner);
        console2.log("  ownership offered to", r.owner);
    }

    function _check(Deployed memory d, Rail memory r) private {
        if (d.factory.launchHook() != r.hook) revert HookNotWired();
        if (d.factory.quoteRegistry() != address(d.registry)) revert QuoteRegistryNotWired();
        launchpadAdmitted = QuoteFeeHook(payable(r.hook)).allowedLaunchpad(address(d.factory));
        if (!launchpadAdmitted && QuoteFeeHook(payable(r.hook)).owner() == r.broadcaster) {
            revert LaunchpadNotAdmitted();
        }
    }

    function _record(Deployed memory d, Rail memory r) private {
        console2.log("etherFactory     ", address(d.factory));
        console2.log("etherFeeRouter   ", address(d.feeRouter));
        console2.log("etherLaunchRouter", address(d.launchRouter));
        console2.log("etherRegistry    ", address(d.registry));
        console2.log("creatorFeeShareBps", d.factory.LP_FEE_CREATOR_BPS());
        console2.log("routerBurnShareBps", d.feeRouter.BURN_SHARE_BPS());
        console2.log("launchFee", d.factory.launchFee());
        console2.log("launchpadAdmitted", launchpadAdmitted);
        if (!launchpadAdmitted) {
            console2.log("LAUNCHPAD NOT YET ADMITTED. No launch can be created until this is sent:");
            console2.log(
                string.concat(
                    "setLaunchpad(address,bool) on QuoteFeeHook ",
                    vm.toString(r.hook),
                    " with (",
                    vm.toString(address(d.factory)),
                    ", true), sent by its owner ",
                    vm.toString(QuoteFeeHook(payable(r.hook)).owner())
                )
            );
        }
        if (r.owner != r.broadcaster) {
            console2.log("ACCEPT OWNERSHIP: acceptOwnership() on the factory", address(d.factory));
            if (r.existingRegistry == address(0)) {
                console2.log("  and on the registry", address(d.registry));
            }
            console2.log("  sent by", r.owner);
        }

        string memory network = _networkKey();
        if (bytes(network).length == 0 || !_writesDeployments()) return;
        string memory prefix = r.creatorFeeShareBps == 0 ? ".etherFactory" : ".etherFoundersFactory";
        vm.writeJson(
            vm.toString(address(d.factory)),
            "./deployments.json",
            string.concat(".", network, prefix)
        );
        string memory routerKey =
            r.creatorFeeShareBps == 0 ? ".etherFeeRouter" : ".etherFoundersRouter";
        vm.writeJson(
            vm.toString(address(d.feeRouter)),
            "./deployments.json",
            string.concat(".", network, routerKey)
        );
        vm.writeJson(
            vm.toString(address(d.launchRouter)),
            "./deployments.json",
            string.concat(".", network, ".etherLaunchRouter")
        );
        vm.writeJson(
            vm.toString(address(d.registry)),
            "./deployments.json",
            string.concat(".", network, ".etherRegistry")
        );
    }

    function _recordedAddress(string memory field) private view returns (address) {
        string memory network = _networkKey();
        if (bytes(network).length == 0) return address(0);
        string memory record = vm.readFile("./deployments.json");
        string memory key = string.concat(".", network, ".", field);
        if (!vm.keyExistsJson(record, key)) return address(0);
        return vm.parseJsonAddress(record, key);
    }

    function _writesDeployments() private view returns (bool) {
        return
            vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && vm.envOr("WRITE_DEPLOYMENTS", true);
    }

    function _networkKey() private view returns (string memory) {
        if (block.chainid == RH_MAINNET) return "robinhoodMainnet";
        if (block.chainid == RH_TESTNET) return "robinhoodTestnet";
        return "";
    }
}
