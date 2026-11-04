// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { HookMiner, IArbSys } from "./Deploy.s.sol";
import { PositionManagerWiring } from "./PositionManagerWiring.sol";
import { LaunchLens } from "../src/LaunchLens.sol";
import { EtherCollectionDeployer } from "../src/ether/EtherCollectionDeployer.sol";
import { EtherLaunchRouter } from "../src/ether/EtherLaunchRouter.sol";
import { EtherQuoteRegistry } from "../src/ether/EtherQuoteRegistry.sol";
import { FeeLiquidityLaunchFactory } from "../src/ether/FeeLiquidityLaunchFactory.sol";
import { FeeLiquidityLockerDeployer } from "../src/ether/FeeLiquidityLockerDeployer.sol";
import { FeeLiquidityPoolDeployer } from "../src/ether/FeeLiquidityPoolDeployer.sol";
import { FeeLiquidityHook } from "../src/hook/FeeLiquidityHook.sol";
import { ILaunchHook } from "../src/hook/interfaces/ILaunchHook.sol";
import { IAllowanceTransfer } from "../src/interfaces/IAllowanceTransfer.sol";
import { ILaunchPositionManager } from "../src/interfaces/ILaunchPositionManager.sol";
import { IQuoteRegistry } from "../src/interfaces/IQuoteRegistry.sol";
import { CompoundLiquidity } from "../src/libraries/CompoundLiquidity.sol";
import { CurveCut } from "../src/libraries/CurveCut.sol";
import { LockerDeployer } from "../src/libraries/LockerDeployer.sol";
import { ObjectVestingDeployer } from "../src/libraries/ObjectVestingDeployer.sol";
import { PermanentLiquidity } from "../src/libraries/PermanentLiquidity.sol";
import { PoolDeployer } from "../src/libraries/PoolDeployer.sol";
import { SaltedTokenDeployer } from "../src/libraries/SaltedTokenDeployer.sol";
import { VestingDeployer } from "../src/libraries/VestingDeployer.sol";

/// Open the fee-liquidity generation: mine and deploy `FeeLiquidityHook`, deploy
/// `FeeLiquidityLaunchFactory` with its library chain, an `EtherQuoteRegistry` holding the ether
/// generation's native row, and the `EtherLaunchRouter` and `LaunchLens` bound to the new hook,
/// then wire all of it. `docs/ops/FEE_LIQUIDITY_RUNBOOK.md` is the operator's side of this file.
///
/// Build and run it under `FOUNDRY_PROFILE=standard_lp` and no other. At the default profile's
/// 1,500 optimizer runs the hook is 25,622 bytes and `FeeLiquidityLockerDeployer` 26,183, both
/// over EIP-170, and a v4 hook cannot be split behind a proxy because its permissions are the
/// low bits of its own address. The salt is mined against the hook's creation code, so a salt
/// from one profile is a different address under another; refusing every other profile by name
/// keeps a run from mining an address its own broadcast cannot deploy to.
///
/// The hook is mined against the canonical CREATE2 deployer `MineQuoteFeeHook.s.sol` uses, for
/// the same bits (`0x2ACC`), with its owner in the creation code. That owner is permanent in the
/// sense `MineLaunchHook.s.sol` explains, so a run refuses an owner with no code unless the caller
/// says it is a key they hold. When the owner is the broadcaster the run sends the hook's two
/// owner calls itself (`setPositionManager`, then `setLaunchpad` for the new factory); when it is
/// anybody else the run prints both for that owner to send before the first launch.
///
/// Every library the factory reaches is linked by address, and forge deploys all eleven from the
/// broadcaster at the head of the broadcast. The record names them under `feeLiquidityLibraries`
/// because verification has to recompile against exactly those addresses.
///
///   Environment:
///     POOL_MANAGER          the v4 PoolManager. Defaults to the network record's `poolManager`.
///     PERMIT2               for the launch router's ERC-20 inputs. Defaults to the canonical.
///     HOOK_OWNER            the owner baked into the hook. Defaults to the broadcaster.
///     OWNER_IS_EOA          set when HOOK_OWNER is a key someone holds rather than a contract.
///     FACTORY_OWNER         who the two-step handoff of the factory, the registry and (when the
///                           broadcaster owns it) the hook is opened to. Defaults to the
///                           broadcaster, which opens none.
///     TREASURY              where the treasury's 30% of every trade fee, the opening tax, the
///                           launch fees and a dormant launch's released share go.
///     PLATFORM_SIGNER       the factory's platform signer.
///     COMPOUNDER            the one address allowed to deposit a locked launch's fee liquidity.
///     NATIVE_MIN_COMPOUND   the least ETH one deposit may carry, in wei. Unset keeps the
///                           factory's 0.01 ETH; 0 closes native deposits.
///     LAUNCH_FEE            the launch fee in wei. Unset keeps the default (0.0005 ETH).
///     NFT_PROTOCOL_FEE_BPS  the protocol's cut of mints. Unset keeps the default (250).
///     ALLOW_MAINNET_DEPLOY  must be true to broadcast on chain 4663.
///     WRITE_DEPLOYMENTS     false to broadcast without touching the record.
contract DeployFeeLiquidity is Script {
    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    address internal constant CANONICAL_CREATE2 = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant CANONICAL_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant ARB_SYS = 0x0000000000000000000000000000000000000064;
    /// A forked EVM runs Arbitrum's precompiles as INVALID, which burns a whole call frame's gas;
    /// `Deploy.s.sol` measured what an uncapped read does to a run's budget.
    uint256 internal constant ARB_SYS_GAS = 100_000;
    uint160 internal constant HOOK_FLAGS = 0x2ACC;
    uint160 internal constant HOOK_FLAG_MASK = uint160((1 << 14) - 1);
    string internal constant PROFILE = "standard_lp";
    string internal constant DEPLOYMENTS = "./deployments.json";

    /// `DeployEther.s.sol`'s native row, restated because a script's constants cannot be read
    /// from another script. `DeployFeeLiquidityScript.t.sol` holds the two together.
    uint256 internal constant NATIVE_RESERVE = 1_607_988_732_394_366_198;
    uint256 internal constant NATIVE_TARGET = 4_019_971_830_985_915_495;
    uint256 internal constant NATIVE_MIN_PIECE_PRICE = 1e15;

    error NotTheStandardLpProfile(string profile);
    error MainnetNotAuthorized();
    error UnsupportedChain(uint256 chainId);
    error AddressRequired(string variableName);
    error NoCodeAt(address target);
    error PositionManagerPoolMismatch(address positionManager);
    error HookOwnerHasNoCode(address owner);
    error HookAlreadyDeployed(address hook);
    error HookDeployFailed();
    error WiringFailed(string what);

    struct Config {
        address poolManager;
        address positionManager;
        address permit2;
        address hookOwner;
        bool ownerIsEoa;
        address owner;
        address treasury;
        address platformSigner;
        address compounder;
        bool setNativeMinCompound;
        uint256 nativeMinCompound;
        bool setLaunchFee;
        uint256 launchFee;
        bool setNftProtocolFeeBps;
        uint96 nftProtocolFeeBps;
    }

    struct Deployed {
        FeeLiquidityHook hook;
        bytes32 hookSalt;
        bytes32 hookInitCodeHash;
        FeeLiquidityLaunchFactory factory;
        EtherQuoteRegistry registry;
        EtherLaunchRouter launchRouter;
        LaunchLens launchLens;
    }

    function run() external returns (Deployed memory) {
        return deploy(configFromEnv());
    }

    /// The run itself, from a resolved `Config`, so a test drives it without the process
    /// environment, which forge does not sandbox per test. Both guards are read here rather than
    /// in `run()`, so no entry point mines under the wrong build or broadcasts to 4663 without
    /// the flag.
    function deploy(Config memory c) public returns (Deployed memory d) {
        guard(
            block.chainid,
            vm.isContext(VmSafe.ForgeContext.ScriptBroadcast),
            vm.envOr("ALLOW_MAINNET_DEPLOY", false),
            vm.envOr("FOUNDRY_PROFILE", string("default"))
        );
        address broadcaster = tx.origin;
        _preflight(c, broadcaster);

        bytes memory initcode = abi.encodePacked(
            type(FeeLiquidityHook).creationCode,
            abi.encode(IPoolManager(c.poolManager), c.hookOwner)
        );
        address hook;
        (hook, d.hookSalt) = HookMiner.find(CANONICAL_CREATE2, HOOK_FLAGS, initcode);
        d.hookInitCodeHash = keccak256(initcode);
        // The same owner, PoolManager and build always mine the same address, so code there is
        // an earlier run of this script. Resume that broadcast (`forge script --resume`) rather
        // than mine around it and leave two hooks.
        if (hook.code.length != 0) revert HookAlreadyDeployed(hook);
        d.hook = FeeLiquidityHook(payable(hook));
        bool ownsHook = c.hookOwner == broadcaster;

        vm.startBroadcast();
        (bool ok,) = CANONICAL_CREATE2.call(abi.encodePacked(d.hookSalt, initcode));
        if (!ok || hook.code.length == 0) revert HookDeployFailed();
        // `register` refuses every launch until this is set, so it goes first.
        if (ownsHook) d.hook.setPositionManager(c.positionManager);

        // Owned by the broadcaster until the handoff below, so this run can wire it.
        d.factory = new FeeLiquidityLaunchFactory(
            c.poolManager, c.treasury, c.platformSigner, broadcaster
        );
        if (c.setLaunchFee) d.factory.setLaunchFee(c.launchFee);
        if (c.setNftProtocolFeeBps) d.factory.setNftProtocolFeeBps(c.nftProtocolFeeBps);
        d.factory.setLaunchHook(hook);
        if (ownsHook) d.hook.setLaunchpad(address(d.factory), true);

        d.registry = new EtherQuoteRegistry(broadcaster);
        d.registry.approveQuote(address(0), nativeEconomics());
        d.factory.setQuoteRegistry(address(d.registry));
        d.factory.setCompounder(c.compounder);
        if (c.setNativeMinCompound) d.factory.setMinCompound(address(0), c.nativeMinCompound);

        // Both are bound to one hook at construction, so a new hook needs its own pair: the
        // router is what fills a buy to the curve's end, the lens what boards and the indexer
        // read launches through.
        d.launchRouter = new EtherLaunchRouter(
            IPoolManager(c.poolManager), ILaunchHook(hook), IAllowanceTransfer(c.permit2)
        );
        d.launchLens = new LaunchLens(ILaunchHook(hook));

        if (c.owner != broadcaster) {
            d.factory.transferOwnership(c.owner);
            d.registry.transferOwnership(c.owner);
            if (ownsHook) d.hook.transferOwnership(c.owner);
        }
        vm.stopBroadcast();

        _check(d, c, broadcaster);
        _report(d, c, broadcaster);
        _record(d, c);
    }

    /// The two refusals, pure so a test can hold them without touching the environment. The
    /// profile is checked on every run, a dry run included, because a salt mined under another
    /// build names an address no `standard_lp` broadcast will reach. The mainnet flag is checked
    /// on a broadcast only: a simulation against 4663 sends nothing.
    function guard(uint256 chainId, bool broadcasting, bool allowMainnet, string memory profile)
        public
        pure
    {
        if (keccak256(bytes(profile)) != keccak256(bytes(PROFILE))) {
            revert NotTheStandardLpProfile(profile);
        }
        if (chainId == RH_MAINNET && broadcasting && !allowMainnet) revert MainnetNotAuthorized();
    }

    /// The ether generation's native row: the standard opening on both shapes and Pons's
    /// multiple to graduation. `DeployEther.s.sol` names where each figure is derived.
    function nativeEconomics() public pure returns (IQuoteRegistry.QuoteEconomics memory e) {
        e.phantomQuote = NATIVE_RESERVE;
        e.standalonePhantomQuote = NATIVE_RESERVE;
        e.graduationThreshold = NATIVE_TARGET;
        e.decimals = 18;
        e.minPriceQuote = NATIVE_MIN_PIECE_PRICE;
    }

    function configFromEnv() public view returns (Config memory c) {
        c.poolManager = vm.envOr("POOL_MANAGER", _recordedAddress("poolManager"));
        c.positionManager = PositionManagerWiring.requiredManager();
        c.permit2 = vm.envOr("PERMIT2", CANONICAL_PERMIT2);
        c.hookOwner = vm.envOr("HOOK_OWNER", tx.origin);
        c.ownerIsEoa = vm.envOr("OWNER_IS_EOA", false);
        c.owner = vm.envOr("FACTORY_OWNER", tx.origin);
        c.treasury = vm.envAddress("TREASURY");
        c.platformSigner = vm.envAddress("PLATFORM_SIGNER");
        c.compounder = vm.envAddress("COMPOUNDER");
        uint256 nativeMinimum = vm.envOr("NATIVE_MIN_COMPOUND", type(uint256).max);
        c.setNativeMinCompound = nativeMinimum != type(uint256).max;
        if (c.setNativeMinCompound) c.nativeMinCompound = nativeMinimum;
        uint256 launchFee = vm.envOr("LAUNCH_FEE", type(uint256).max);
        c.setLaunchFee = launchFee != type(uint256).max;
        if (c.setLaunchFee) c.launchFee = launchFee;
        uint256 nftFee = vm.envOr("NFT_PROTOCOL_FEE_BPS", type(uint256).max);
        c.setNftProtocolFeeBps = nftFee != type(uint256).max;
        if (c.setNftProtocolFeeBps) c.nftProtocolFeeBps = uint96(nftFee);
    }

    function _preflight(Config memory c, address broadcaster) private view {
        // The hook refuses every launch without the canonical PositionManager, which only the
        // two Robinhood networks name.
        if (block.chainid != RH_MAINNET && block.chainid != RH_TESTNET) {
            revert UnsupportedChain(block.chainid);
        }
        if (c.poolManager == address(0)) revert AddressRequired("POOL_MANAGER");
        if (c.positionManager == address(0)) revert AddressRequired("POSITION_MANAGER");
        if (c.permit2 == address(0)) revert AddressRequired("PERMIT2");
        if (c.hookOwner == address(0)) revert AddressRequired("HOOK_OWNER");
        if (c.owner == address(0)) revert AddressRequired("FACTORY_OWNER");
        if (c.treasury == address(0)) revert AddressRequired("TREASURY");
        if (c.platformSigner == address(0)) revert AddressRequired("PLATFORM_SIGNER");
        if (c.compounder == address(0)) revert AddressRequired("COMPOUNDER");
        if (c.poolManager.code.length == 0) revert NoCodeAt(c.poolManager);
        if (c.positionManager.code.length == 0) revert NoCodeAt(c.positionManager);
        if (c.permit2.code.length == 0) revert NoCodeAt(c.permit2);
        if (CANONICAL_CREATE2.code.length == 0) revert NoCodeAt(CANONICAL_CREATE2);
        if (address(ILaunchPositionManager(c.positionManager).poolManager()) != c.poolManager) {
            revert PositionManagerPoolMismatch(c.positionManager);
        }
        if (c.hookOwner != broadcaster && c.hookOwner.code.length == 0 && !c.ownerIsEoa) {
            revert HookOwnerHasNoCode(c.hookOwner);
        }
    }

    /// Everything the run set, read back. A wrong answer here fails the run before the record is
    /// written, so the record never names a set that would not launch.
    function _check(Deployed memory d, Config memory c, address broadcaster) private view {
        FeeLiquidityHook hook = d.hook;
        FeeLiquidityLaunchFactory factory = d.factory;
        if (uint160(address(hook)) & HOOK_FLAG_MASK != HOOK_FLAGS) revert WiringFailed("flags");
        if (address(hook.POOL_MANAGER()) != c.poolManager) revert WiringFailed("pool manager");
        if (c.hookOwner == broadcaster) {
            if (hook.POSITION_MANAGER() != c.positionManager) {
                revert WiringFailed("position manager");
            }
            if (!hook.allowedLaunchpad(address(factory))) revert WiringFailed("launchpad");
        }
        if (factory.launchHook() != address(hook)) revert WiringFailed("launch hook");
        if (factory.quoteRegistry() != address(d.registry)) revert WiringFailed("registry");
        if (factory.treasury() != c.treasury) revert WiringFailed("treasury");
        if (factory.platformSigner() != c.platformSigner) revert WiringFailed("platform signer");
        if (factory.compounder() != c.compounder) revert WiringFailed("compounder");
        if (c.setLaunchFee && factory.launchFee() != c.launchFee) revert WiringFailed("launch fee");
        if (c.setNftProtocolFeeBps && factory.nftProtocolFeeBps() != c.nftProtocolFeeBps) {
            revert WiringFailed("nft fee");
        }
        uint256 nativeMinimum =
            c.setNativeMinCompound ? c.nativeMinCompound : factory.DEFAULT_MIN_COMPOUND();
        if (factory.minCompound(address(0)) != nativeMinimum) {
            revert WiringFailed("native minimum");
        }
        if (!d.registry.approvedQuote(address(0))) revert WiringFailed("native row");
        if (
            keccak256(abi.encode(d.registry.quoteEconomics(address(0))))
                != keccak256(abi.encode(nativeEconomics()))
        ) revert WiringFailed("native row");
        if (address(d.launchRouter.HOOK()) != address(hook)) revert WiringFailed("launch router");
        if (address(d.launchLens.HOOK()) != address(hook)) revert WiringFailed("launch lens");
        if (c.owner != broadcaster) {
            if (factory.pendingOwner() != c.owner) revert WiringFailed("factory handoff");
            if (d.registry.pendingOwner() != c.owner) revert WiringFailed("registry handoff");
            if (c.hookOwner == broadcaster && hook.pendingOwner() != c.owner) {
                revert WiringFailed("hook handoff");
            }
        }
    }

    function _report(Deployed memory d, Config memory c, address broadcaster) private view {
        console2.log("fee-liquidity generation (record key, address)");
        console2.log("  feeLiquidityHook         ", address(d.hook));
        console2.log("  feeLiquidityFactory      ", address(d.factory));
        console2.log("  feeLiquidityRegistry     ", address(d.registry));
        console2.log("  feeLiquidityLaunchRouter ", address(d.launchRouter));
        console2.log("  feeLiquidityLaunchLens   ", address(d.launchLens));
        console2.log("  feeLiquidityCompounder   ", c.compounder);
        console2.log("  create2Deployer          ", CANONICAL_CREATE2);
        console2.log("  feeLiquidityHookSalt");
        console2.logBytes32(d.hookSalt);
        console2.log("  feeLiquidityHookInitCodeHash");
        console2.logBytes32(d.hookInitCodeHash);
        console2.log("  feeLiquidityDeployBlock  ", _chainHeight());
        console2.log("feeLiquidityLibraries");
        console2.log("  FeeLiquidityPoolDeployer  ", address(FeeLiquidityPoolDeployer));
        console2.log("  FeeLiquidityLockerDeployer", address(FeeLiquidityLockerDeployer));
        console2.log("  CompoundLiquidity         ", address(CompoundLiquidity));
        console2.log("  CurveCut                  ", address(CurveCut));
        console2.log("  PermanentLiquidity        ", address(PermanentLiquidity));
        console2.log("  PoolDeployer              ", address(PoolDeployer));
        console2.log("  LockerDeployer            ", address(LockerDeployer));
        console2.log("  EtherCollectionDeployer   ", address(EtherCollectionDeployer));
        console2.log("  VestingDeployer           ", address(VestingDeployer));
        console2.log("  ObjectVestingDeployer     ", address(ObjectVestingDeployer));
        console2.log("  SaltedTokenDeployer       ", address(SaltedTokenDeployer));
        console2.log("settings");
        console2.log("  treasury                 ", c.treasury);
        console2.log("  platformSigner           ", c.platformSigner);
        console2.log("  native minimum deposit   ", d.factory.minCompound(address(0)));
        console2.log("  launch fee               ", d.factory.launchFee());
        console2.log("  hook owner               ", c.hookOwner);

        if (c.hookOwner != broadcaster) {
            console2.log("HOOK NOT YET WIRED. No launch can be created until its owner sends both:");
            console2.log(
                string.concat(
                    "  1. setPositionManager(address) on ",
                    vm.toString(address(d.hook)),
                    " with (",
                    vm.toString(c.positionManager),
                    ")"
                )
            );
            console2.log(
                string.concat(
                    "  2. setLaunchpad(address,bool) on ",
                    vm.toString(address(d.hook)),
                    " with (",
                    vm.toString(address(d.factory)),
                    ", true)"
                )
            );
            console2.log("  sent by", c.hookOwner);
        }
        if (c.owner != broadcaster) {
            console2.log("ACCEPT OWNERSHIP: acceptOwnership() on the factory", address(d.factory));
            console2.log("  and on the registry", address(d.registry));
            if (c.hookOwner == broadcaster) console2.log("  and on the hook", address(d.hook));
            console2.log("  sent by", c.owner);
        }
    }

    function _record(Deployed memory d, Config memory c) private {
        string memory network = _networkKey();
        if (
            bytes(network).length == 0 || !vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                || !vm.envOr("WRITE_DEPLOYMENTS", true)
        ) return;
        string memory prefix = string.concat(".", network, ".");
        vm.writeJson(
            vm.toString(address(d.hook)), DEPLOYMENTS, string.concat(prefix, "feeLiquidityHook")
        );
        vm.writeJson(
            vm.toString(d.hookSalt), DEPLOYMENTS, string.concat(prefix, "feeLiquidityHookSalt")
        );
        vm.writeJson(
            vm.toString(d.hookInitCodeHash),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityHookInitCodeHash")
        );
        vm.writeJson(
            vm.toString(address(d.factory)),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityFactory")
        );
        vm.writeJson(
            vm.toString(address(d.registry)),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityRegistry")
        );
        vm.writeJson(
            vm.toString(address(d.launchRouter)),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityLaunchRouter")
        );
        vm.writeJson(
            vm.toString(address(d.launchLens)),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityLaunchLens")
        );
        vm.writeJson(
            vm.toString(c.compounder), DEPLOYMENTS, string.concat(prefix, "feeLiquidityCompounder")
        );
        vm.writeJson(
            vm.toString(_chainHeight()),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityDeployBlock")
        );
        vm.writeJson(_libraryRecord(), DEPLOYMENTS, string.concat(prefix, "feeLiquidityLibraries"));
    }

    /// The eleven libraries the factory reaches, directly or through another library. Their
    /// addresses are in the factory's and each other's bytecode, so verification recompiles
    /// against exactly these, and the broadcast log that also holds them is not committed.
    function _libraryRecord() private returns (string memory) {
        string memory libs = "feeLiquidityLibraries";
        vm.serializeAddress(libs, "FeeLiquidityPoolDeployer", address(FeeLiquidityPoolDeployer));
        vm.serializeAddress(libs, "FeeLiquidityLockerDeployer", address(FeeLiquidityLockerDeployer));
        vm.serializeAddress(libs, "CompoundLiquidity", address(CompoundLiquidity));
        vm.serializeAddress(libs, "CurveCut", address(CurveCut));
        vm.serializeAddress(libs, "PermanentLiquidity", address(PermanentLiquidity));
        vm.serializeAddress(libs, "PoolDeployer", address(PoolDeployer));
        vm.serializeAddress(libs, "LockerDeployer", address(LockerDeployer));
        vm.serializeAddress(libs, "EtherCollectionDeployer", address(EtherCollectionDeployer));
        vm.serializeAddress(libs, "VestingDeployer", address(VestingDeployer));
        vm.serializeAddress(libs, "ObjectVestingDeployer", address(ObjectVestingDeployer));
        return vm.serializeAddress(libs, "SaltedTokenDeployer", address(SaltedTokenDeployer));
    }

    /// The chain's own height for the record, which services hand to `eth_getLogs` as a start.
    /// On an Orbit chain the EVM's `NUMBER` is the parent chain's height, so it comes from ArbSys
    /// (`Deploy.s.sol`'s `recordedBlock` has the whole story). A failed read falls back to
    /// `block.number` rather than reverting, because by now the contracts are broadcast and an
    /// aborted run would leave them live with no record.
    function _chainHeight() private view returns (uint256) {
        (bool ok, bytes memory answer) =
            ARB_SYS.staticcall{ gas: ARB_SYS_GAS }(abi.encodeCall(IArbSys.arbBlockNumber, ()));
        if (!ok || answer.length < 32) return block.number;
        uint256 height = abi.decode(answer, (uint256));
        return height == 0 ? block.number : height;
    }

    function _recordedAddress(string memory field) private view returns (address) {
        string memory network = _networkKey();
        if (bytes(network).length == 0) return address(0);
        string memory record = vm.readFile(DEPLOYMENTS);
        string memory key = string.concat(".", network, ".", field);
        if (!vm.keyExistsJson(record, key)) return address(0);
        return vm.parseJsonAddress(record, key);
    }

    function _networkKey() private view returns (string memory) {
        if (block.chainid == RH_MAINNET) return "robinhoodMainnet";
        if (block.chainid == RH_TESTNET) return "robinhoodTestnet";
        return "";
    }
}
