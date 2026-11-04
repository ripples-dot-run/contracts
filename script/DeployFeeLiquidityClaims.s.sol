// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IArbSys } from "./Deploy.s.sol";
import { EtherCollectionDeployer } from "../src/ether/EtherCollectionDeployer.sol";
import { FeeLiquidityClaimsLaunchFactory } from "../src/ether/FeeLiquidityClaimsLaunchFactory.sol";
import {
    FeeLiquidityClaimsLockerDeployer
} from "../src/ether/FeeLiquidityClaimsLockerDeployer.sol";
import { FeeLiquidityClaimsPoolDeployer } from "../src/ether/FeeLiquidityClaimsPoolDeployer.sol";
import { FeeLiquidityLaunchFactory } from "../src/ether/FeeLiquidityLaunchFactory.sol";
import { ClaimsSettlement } from "../src/libraries/ClaimsSettlement.sol";
import { CompoundLiquidity } from "../src/libraries/CompoundLiquidity.sol";
import { CurveCut } from "../src/libraries/CurveCut.sol";
import { LockerDeployer } from "../src/libraries/LockerDeployer.sol";
import { ObjectVestingDeployer } from "../src/libraries/ObjectVestingDeployer.sol";
import { PermanentLiquidity } from "../src/libraries/PermanentLiquidity.sol";
import { PoolDeployer } from "../src/libraries/PoolDeployer.sol";
import { SaltedTokenDeployer } from "../src/libraries/SaltedTokenDeployer.sol";
import { VestingDeployer } from "../src/libraries/VestingDeployer.sol";

/// The list `EtherQuoteRegistry` keeps of every quote it has ever approved, paged.
interface IQuoteList {
    function quoteCount() external view returns (uint256);
    function quotes(uint256 offset, uint256 limit) external view returns (address[] memory);
}

/// What the deploy and the read-back both hold the claims factory to: every setting the owner of
/// a fee-liquidity factory can change, read off the live factory at the moment of the check.
abstract contract FeeLiquidityClaimsSettings is Script {
    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    string internal constant DEPLOYMENTS = "./deployments.json";

    error WiringFailed(string what);
    error AddressRequired(string variableName);
    error NoCodeAt(address target);

    /// What the live factory is set to, and the claims factory is set to match. `quotes` is every
    /// quote the shared registry lists, the native one included, with its minimum beside it.
    struct Settings {
        address treasury;
        address platformSigner;
        address registry;
        address compounder;
        uint256 launchFee;
        uint96 nftProtocolFeeBps;
        address feePassCollection;
        string assetOrigin;
        address[] quotes;
        uint256[] minimums;
    }

    function settingsOf(FeeLiquidityLaunchFactory live) public view returns (Settings memory s) {
        s.treasury = live.treasury();
        s.platformSigner = live.platformSigner();
        s.registry = live.quoteRegistry();
        s.compounder = live.compounder();
        s.launchFee = live.launchFee();
        s.nftProtocolFeeBps = live.nftProtocolFeeBps();
        s.feePassCollection = live.feePassCollection();
        s.assetOrigin = live.assetOrigin();
        s.quotes = _quotesOf(s.registry);
        s.minimums = new uint256[](s.quotes.length);
        for (uint256 i = 0; i < s.quotes.length; i++) {
            s.minimums[i] = live.minCompound(s.quotes[i]);
        }
    }

    /// Every listed quote, with the native one first whether the registry lists it or not.
    function _quotesOf(address registry) internal view returns (address[] memory out) {
        uint256 n = IQuoteList(registry).quoteCount();
        address[] memory listed = IQuoteList(registry).quotes(0, n);
        bool hasNative;
        for (uint256 i = 0; i < listed.length; i++) {
            if (listed[i] == address(0)) hasNative = true;
        }
        out = new address[](listed.length + (hasNative ? 0 : 1));
        uint256 at;
        if (!hasNative) out[at++] = address(0);
        for (uint256 i = 0; i < listed.length; i++) {
            out[at++] = listed[i];
        }
    }

    /// The factory is the live one in every setting, on the same hook and PoolManager.
    function _checkSettings(
        FeeLiquidityLaunchFactory factory,
        Settings memory s,
        address hook,
        address poolManager
    ) internal view {
        if (factory.launchHook() != hook) revert WiringFailed("hook");
        if (address(factory.POOL_MANAGER()) != poolManager) revert WiringFailed("pool manager");
        if (factory.treasury() != s.treasury) revert WiringFailed("treasury");
        if (factory.platformSigner() != s.platformSigner) revert WiringFailed("platform signer");
        if (factory.quoteRegistry() != s.registry) revert WiringFailed("registry");
        if (factory.compounder() != s.compounder) revert WiringFailed("compounder");
        if (factory.launchFee() != s.launchFee) revert WiringFailed("launch fee");
        if (factory.nftProtocolFeeBps() != s.nftProtocolFeeBps) revert WiringFailed("nft fee");
        if (factory.feePassCollection() != s.feePassCollection) revert WiringFailed("fee pass");
        if (keccak256(bytes(factory.assetOrigin())) != keccak256(bytes(s.assetOrigin))) {
            revert WiringFailed("asset origin");
        }
        for (uint256 i = 0; i < s.quotes.length; i++) {
            if (factory.minCompound(s.quotes[i]) != s.minimums[i]) {
                revert WiringFailed(string.concat("minimum for ", vm.toString(s.quotes[i])));
            }
        }
        if (address(factory).code.length > 24_576) revert WiringFailed("factory size");
    }

    function _recordedAddress(string memory field) internal view returns (address) {
        string memory network = _networkKey();
        if (bytes(network).length == 0) return address(0);
        string memory record = vm.readFile(DEPLOYMENTS);
        string memory key = string.concat(".", network, ".", field);
        if (!vm.keyExistsJson(record, key)) return address(0);
        return vm.parseJsonAddress(record, key);
    }

    function _networkKey() internal view returns (string memory) {
        if (block.chainid == RH_MAINNET) return "robinhoodMainnet";
        if (block.chainid == RH_TESTNET) return "robinhoodTestnet";
        return "";
    }
}

/// Open `FeeLiquidityClaimsLaunchFactory` beside the live fee-liquidity factory, on the live
/// `FeeLiquidityHook`: same hook, same registry, same compounder, same fees, and every launch's
/// tokens held in the PoolManager as its locker's claims from the launch transaction on.
/// `docs/ops/FEE_LIQUIDITY_RUNBOOK.md` ("The claims factory") is the operator's side of this file.
///
/// Nothing about the hook changes, so nothing is mined: the run deploys the factory and the
/// three libraries only it needs (`FeeLiquidityClaimsPoolDeployer`,
/// `FeeLiquidityClaimsLockerDeployer`, `ClaimsSettlement`), and links the other nine at the
/// addresses the live generation deployed, which the record keeps under `feeLiquidityLibraries`.
/// Pass them with `--libraries`, one per entry; a run on 4663 refuses to go on when any of the
/// nine resolves anywhere else, because forge would otherwise deploy a second set unasked. The
/// three new ones are held to this checkout's build wherever they resolve, so a `--libraries`
/// entry naming one of them cannot point the factory at other code.
///
/// Every setting is read off the live factory at the moment of the run and copied, the deposit
/// minimum of every quote the shared registry lists included, then read back from the new one.
/// The broadcaster wires it and opens the two-step handoff to the live factory's owner, the Safe.
/// The Safe then accepts the factory first; `ReadBackFeeLiquidityClaims` below confirms the Safe
/// owns it and that nothing moved; and only then does the Safe admit it on the hook. The run
/// prints both calls with their calldata. Until the admission lands no launch can be created on
/// it (`NotLaunchpad`), and once the acceptance has landed the deployer key holds nothing.
///
/// Build and run it under `FOUNDRY_PROFILE=standard_lp`, the profile the live generation was
/// built and verified under: at the default profile's 1,500 optimizer runs the locker's deployer
/// library does not fit EIP-170.
///
///   Environment:
///     FEE_LIQUIDITY_HOOK      the hook. Defaults to the record's `feeLiquidityHook`.
///     LIVE_FEE_LIQUIDITY_FACTORY  the factory whose settings are copied. Defaults to the
///                             record's `feeLiquidityFactory`.
///     POOL_MANAGER            Defaults to the record's `poolManager`.
///     FACTORY_OWNER           who the handoff is opened to. Defaults to the live factory's owner.
///     ALLOW_MAINNET_DEPLOY    must be true to broadcast on chain 4663.
///     WRITE_DEPLOYMENTS       false to broadcast without touching the record.
contract DeployFeeLiquidityClaims is FeeLiquidityClaimsSettings {
    address internal constant ARB_SYS = 0x0000000000000000000000000000000000000064;
    /// A forked EVM runs Arbitrum's precompiles as INVALID; see `DeployFeeLiquidity.s.sol`.
    uint256 internal constant ARB_SYS_GAS = 100_000;
    string internal constant PROFILE = "standard_lp";

    error NotTheStandardLpProfile(string profile);
    error MainnetNotAuthorized();
    /// One of the nine shared libraries resolves to an address other than the live one.
    error NotTheLiveLibrary(string name, address linked, address live);
    /// One of the three new libraries resolves to code this checkout did not build.
    error NotTheLocalLibrary(string name, address linked);

    struct Config {
        address hook;
        address poolManager;
        address liveFactory;
        address owner;
        /// Hold the nine shared libraries to the record's addresses. On for every run on 4663.
        bool liveLibraries;
    }

    function run() external returns (FeeLiquidityClaimsLaunchFactory) {
        return deploy(configFromEnv());
    }

    function deploy(Config memory c) public returns (FeeLiquidityClaimsLaunchFactory factory) {
        guard(
            block.chainid,
            vm.isContext(VmSafe.ForgeContext.ScriptBroadcast),
            vm.envOr("ALLOW_MAINNET_DEPLOY", false),
            vm.envOr("FOUNDRY_PROFILE", string("default"))
        );
        if (c.hook == address(0)) revert AddressRequired("FEE_LIQUIDITY_HOOK");
        if (c.liveFactory == address(0)) revert AddressRequired("LIVE_FEE_LIQUIDITY_FACTORY");
        if (c.poolManager == address(0)) revert AddressRequired("POOL_MANAGER");
        if (c.owner == address(0)) revert AddressRequired("FACTORY_OWNER");
        if (c.hook.code.length == 0) revert NoCodeAt(c.hook);
        if (c.liveFactory.code.length == 0) revert NoCodeAt(c.liveFactory);
        if (c.liveLibraries) _requireLiveLibraries();
        _requireLocalLibraries();

        FeeLiquidityLaunchFactory live = FeeLiquidityLaunchFactory(payable(c.liveFactory));
        if (live.launchHook() != c.hook) revert WiringFailed("the live factory's hook");
        if (address(live.POOL_MANAGER()) != c.poolManager) revert WiringFailed("pool manager");
        Settings memory s = settingsOf(live);
        address broadcaster = tx.origin;

        vm.startBroadcast();
        factory = new FeeLiquidityClaimsLaunchFactory(
            c.poolManager, s.treasury, s.platformSigner, broadcaster
        );
        factory.setLaunchHook(c.hook);
        factory.setQuoteRegistry(s.registry);
        factory.setCompounder(s.compounder);
        for (uint256 i = 0; i < s.quotes.length; i++) {
            if (factory.minCompound(s.quotes[i]) != s.minimums[i]) {
                factory.setMinCompound(s.quotes[i], s.minimums[i]);
            }
        }
        if (factory.launchFee() != s.launchFee) factory.setLaunchFee(s.launchFee);
        if (factory.nftProtocolFeeBps() != s.nftProtocolFeeBps) {
            factory.setNftProtocolFeeBps(s.nftProtocolFeeBps);
        }
        if (s.feePassCollection != address(0)) factory.setFeePassCollection(s.feePassCollection);
        if (bytes(s.assetOrigin).length != 0) factory.setAssetOrigin(s.assetOrigin);
        if (c.owner != broadcaster) factory.transferOwnership(c.owner);
        vm.stopBroadcast();

        FeeLiquidityLaunchFactory wired = FeeLiquidityLaunchFactory(payable(address(factory)));
        _checkSettings(wired, s, c.hook, c.poolManager);
        if (factory.owner() != broadcaster) revert WiringFailed("owner");
        if (c.owner != broadcaster && factory.pendingOwner() != c.owner) {
            revert WiringFailed("handoff");
        }
        _record(factory);
        _print(factory, c, s);
    }

    function guard(uint256 chainId, bool broadcasting, bool allowMainnet, string memory profile)
        public
        pure
    {
        if (keccak256(bytes(profile)) != keccak256(bytes(PROFILE))) {
            revert NotTheStandardLpProfile(profile);
        }
        if (chainId == RH_MAINNET && broadcasting && !allowMainnet) revert MainnetNotAuthorized();
    }

    function configFromEnv() public view returns (Config memory c) {
        c.hook = vm.envOr("FEE_LIQUIDITY_HOOK", _recordedAddress("feeLiquidityHook"));
        c.liveFactory =
            vm.envOr("LIVE_FEE_LIQUIDITY_FACTORY", _recordedAddress("feeLiquidityFactory"));
        c.poolManager = vm.envOr("POOL_MANAGER", _recordedAddress("poolManager"));
        address liveOwner = c.liveFactory.code.length == 0
            ? address(0)
            : FeeLiquidityLaunchFactory(payable(c.liveFactory)).owner();
        c.owner = vm.envOr("FACTORY_OWNER", liveOwner);
        c.liveLibraries = block.chainid == RH_MAINNET;
    }

    /// The nine libraries the live generation deployed and this factory reaches unchanged, by the
    /// name the record keeps them under.
    function sharedLibraries()
        public
        pure
        returns (string[9] memory names, address[9] memory linked)
    {
        names = [
            "CompoundLiquidity",
            "CurveCut",
            "PermanentLiquidity",
            "PoolDeployer",
            "LockerDeployer",
            "EtherCollectionDeployer",
            "VestingDeployer",
            "ObjectVestingDeployer",
            "SaltedTokenDeployer"
        ];
        linked = [
            address(CompoundLiquidity),
            address(CurveCut),
            address(PermanentLiquidity),
            address(PoolDeployer),
            address(LockerDeployer),
            address(EtherCollectionDeployer),
            address(VestingDeployer),
            address(ObjectVestingDeployer),
            address(SaltedTokenDeployer)
        ];
    }

    /// The three libraries only this factory reaches, by artifact.
    function newLibraries()
        public
        pure
        returns (string[3] memory artifacts, address[3] memory linked)
    {
        artifacts = [
            "ClaimsSettlement.sol:ClaimsSettlement",
            "FeeLiquidityClaimsLockerDeployer.sol:FeeLiquidityClaimsLockerDeployer",
            "FeeLiquidityClaimsPoolDeployer.sol:FeeLiquidityClaimsPoolDeployer"
        ];
        linked = [
            address(ClaimsSettlement),
            address(FeeLiquidityClaimsLockerDeployer),
            address(FeeLiquidityClaimsPoolDeployer)
        ];
    }

    function _requireLiveLibraries() private view {
        (string[9] memory names, address[9] memory linked) = sharedLibraries();
        string memory record = vm.readFile(DEPLOYMENTS);
        for (uint256 i = 0; i < names.length; i++) {
            address live = vm.parseJsonAddress(
                record, string.concat(".", _networkKey(), ".feeLiquidityLibraries.", names[i])
            );
            if (linked[i] != live || live.code.length == 0) {
                revert NotTheLiveLibrary(names[i], linked[i], live);
            }
        }
    }

    /// Each new library's code is this checkout's build of it, by runtime code hash. The local
    /// build is linked against the same library addresses the run resolved, so the linked
    /// addresses inside both sides agree by construction, and every library writes its own
    /// address into bytes 1 to 20 of its code when it is deployed, so those are left out.
    function _requireLocalLibraries() private view {
        (string[3] memory artifacts, address[3] memory linked) = newLibraries();
        for (uint256 i = 0; i < artifacts.length; i++) {
            bytes memory expected = vm.getDeployedCode(artifacts[i]);
            bytes memory actual = linked[i].code;
            if (
                actual.length != expected.length || expected.length < 21
                    || _withoutSelf(actual) != _withoutSelf(expected)
            ) revert NotTheLocalLibrary(artifacts[i], linked[i]);
        }
    }

    function _withoutSelf(bytes memory code) private pure returns (bytes32) {
        bytes memory copy = bytes.concat(code);
        for (uint256 i = 1; i < 21; i++) {
            copy[i] = 0;
        }
        return keccak256(copy);
    }

    function _print(FeeLiquidityClaimsLaunchFactory factory, Config memory c, Settings memory s)
        private
        view
    {
        console2.log("fee-liquidity claims factory");
        console2.log("  feeLiquidityClaimsFactory      ", address(factory));
        console2.log("  hook (live, unchanged)         ", c.hook);
        console2.log("  registry (shared)              ", s.registry);
        console2.log("  compounder (shared)            ", s.compounder);
        console2.log("  treasury                       ", s.treasury);
        console2.log("  quotes with their minimum      ", s.quotes.length);
        console2.log("  FeeLiquidityClaimsPoolDeployer ", address(FeeLiquidityClaimsPoolDeployer));
        console2.log(
            "  FeeLiquidityClaimsLockerDeployer", address(FeeLiquidityClaimsLockerDeployer)
        );
        console2.log("  ClaimsSettlement               ", address(ClaimsSettlement));
        console2.log("SAFE 1: accept the factory, sent by", c.owner, "to", address(factory));
        console2.logBytes(abi.encodeWithSignature("acceptOwnership()"));
        console2.log("READ-BACK: ReadBackFeeLiquidityClaims with the factory, before SAFE 2");
        console2.log("SAFE 2: admit the factory on the hook, sent by the hook's owner, to", c.hook);
        console2.logBytes(abi.encodeWithSignature("setLaunchpad(address,bool)", factory, true));
    }

    function _record(FeeLiquidityClaimsLaunchFactory factory) private {
        string memory network = _networkKey();
        if (
            bytes(network).length == 0 || !vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                || !vm.envOr("WRITE_DEPLOYMENTS", true)
        ) return;
        string memory prefix = string.concat(".", network, ".");
        vm.writeJson(
            vm.toString(address(factory)),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityClaimsFactory")
        );
        vm.writeJson(
            vm.toString(_chainHeight()),
            DEPLOYMENTS,
            string.concat(prefix, "feeLiquidityClaimsDeployBlock")
        );
        vm.writeJson(
            _libraryRecord(), DEPLOYMENTS, string.concat(prefix, "feeLiquidityClaimsLibraries")
        );
    }

    /// The twelve libraries the factory reaches: the three it deployed and the nine it shares.
    function _libraryRecord() private returns (string memory json) {
        string memory libs = "feeLiquidityClaimsLibraries";
        vm.serializeAddress(
            libs, "FeeLiquidityClaimsPoolDeployer", address(FeeLiquidityClaimsPoolDeployer)
        );
        vm.serializeAddress(
            libs, "FeeLiquidityClaimsLockerDeployer", address(FeeLiquidityClaimsLockerDeployer)
        );
        json = vm.serializeAddress(libs, "ClaimsSettlement", address(ClaimsSettlement));
        (string[9] memory names, address[9] memory linked) = sharedLibraries();
        for (uint256 i = 0; i < names.length; i++) {
            json = vm.serializeAddress(libs, names[i], linked[i]);
        }
    }

    /// The chain's own height for the record; see `DeployFeeLiquidity._chainHeight`.
    function _chainHeight() private view returns (uint256) {
        (bool ok, bytes memory answer) =
            ARB_SYS.staticcall{ gas: ARB_SYS_GAS }(abi.encodeCall(IArbSys.arbBlockNumber, ()));
        if (!ok || answer.length < 32) return block.number;
        uint256 height = abi.decode(answer, (uint256));
        return height == 0 ? block.number : height;
    }
}

/// The check between the Safe's two calls: once the Safe has accepted the claims factory, it
/// owns it with no handoff left open, and every setting still equals the live factory's. Only
/// then is the factory admitted on the hook. Reads only, and links no library, so it needs no
/// `--libraries`:
///
///   forge script script/DeployFeeLiquidityClaims.s.sol:ReadBackFeeLiquidityClaims \
///     --sig 'run(address)' <factory> --rpc-url <rpc>
///
/// It reverts `WiringFailed` naming the first setting that differs, and `NotTheOwner` when the
/// acceptance has not landed. The same environment overrides as the deploy apply.
contract ReadBackFeeLiquidityClaims is FeeLiquidityClaimsSettings {
    error NotTheOwner(address owner, address pendingOwner, address expected);

    function run(address factory) external view returns (bool admitted) {
        address hook = vm.envOr("FEE_LIQUIDITY_HOOK", _recordedAddress("feeLiquidityHook"));
        address liveFactory =
            vm.envOr("LIVE_FEE_LIQUIDITY_FACTORY", _recordedAddress("feeLiquidityFactory"));
        address poolManager = vm.envOr("POOL_MANAGER", _recordedAddress("poolManager"));
        if (factory.code.length == 0) revert NoCodeAt(factory);
        if (liveFactory.code.length == 0) revert NoCodeAt(liveFactory);
        FeeLiquidityLaunchFactory live = FeeLiquidityLaunchFactory(payable(liveFactory));
        FeeLiquidityLaunchFactory f = FeeLiquidityLaunchFactory(payable(factory));

        address safe = vm.envOr("FACTORY_OWNER", live.owner());
        if (f.owner() != safe || f.pendingOwner() != address(0)) {
            revert NotTheOwner(f.owner(), f.pendingOwner(), safe);
        }
        _checkSettings(f, settingsOf(live), hook, poolManager);

        (bool ok, bytes memory answer) =
            hook.staticcall(abi.encodeWithSignature("allowedLaunchpad(address)", factory));
        admitted = ok && answer.length == 32 && abi.decode(answer, (bool));
        console2.log("READ-BACK OK: the Safe owns the factory and every setting is the live one's");
        console2.log("  factory ", factory);
        console2.log("  owner   ", safe);
        console2.log(
            admitted ? "  already admitted on the hook" : "  not admitted yet: SAFE 2 next"
        );
    }
}
