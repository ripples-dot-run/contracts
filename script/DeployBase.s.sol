// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { HookMiner } from "./Deploy.s.sol";
import { LaunchpadFactory } from "../src/LaunchpadFactory.sol";
import { QuoteFeeFactory } from "../src/QuoteFeeFactory.sol";
import { QuoteFeeRouter } from "../src/QuoteFeeRouter.sol";
import { QuoteRegistry } from "../src/QuoteRegistry.sol";
import { IQuoteRegistry } from "../src/interfaces/IQuoteRegistry.sol";
import { QuoteFeeHook } from "../src/hook/QuoteFeeHook.sol";
import { ILaunchHook } from "../src/hook/interfaces/ILaunchHook.sol";
import { LaunchLens } from "../src/LaunchLens.sol";
import { LaunchRouter } from "../src/LaunchRouter.sol";
import { IAllowanceTransfer } from "../src/interfaces/IAllowanceTransfer.sol";

interface IWrappedEther {
    function decimals() external view returns (uint8);
    function balanceOf(address account) external view returns (uint256);
    function deposit() external payable;
}

/// Base Sepolia's second priced-in asset, so a launch priced in something other than ETH is
/// rehearsed there before ZORA takes the same path on mainnet. A plain ERC-20 and nothing more:
/// no owner, no pause, no block list, no issuer of any kind. Its faucet answers the four calls the
/// site's test-token panel makes of `TestnetWETH` (`faucet`, `FAUCET_AMOUNT`, `nextFaucetAt`,
/// `faucetReserve`), so a wallet claims it from the site the way it claims test WETH on Robinhood
/// Chain's test network.
contract BaseTestCoin is ERC20 {
    /// A hundred coins a claim: a tenth of an ether at the row's thousand to one, which is twenty
    /// graduations of a launch priced in it.
    uint256 public constant FAUCET_AMOUNT = 100e18;
    uint256 public constant FAUCET_COOLDOWN = 1 hours;
    uint256 public constant RESERVE = 1_000_000_000e18;

    mapping(address recipient => uint256 availableAt) public nextFaucetAt;

    event FaucetClaimed(address indexed recipient, uint256 amount, uint256 nextAvailableAt);

    error FaucetCoolingDown(uint256 availableAt);
    error FaucetEmpty(uint256 available, uint256 required);

    constructor() ERC20("Ripples Test Coin", "TCOIN") {
        _mint(address(this), RESERVE);
    }

    function faucet() external returns (uint256 amount) {
        uint256 availableAt = nextFaucetAt[msg.sender];
        if (block.timestamp < availableAt) revert FaucetCoolingDown(availableAt);
        amount = FAUCET_AMOUNT;
        uint256 reserve = balanceOf(address(this));
        if (reserve < amount) revert FaucetEmpty(reserve, amount);
        uint256 next = block.timestamp + FAUCET_COOLDOWN;
        nextFaucetAt[msg.sender] = next;
        _transfer(address(this), msg.sender, amount);
        emit FaucetClaimed(msg.sender, amount, next);
    }

    function faucetReserve() external view returns (uint256) {
        return balanceOf(address(this));
    }
}

/// Wraps one wei of ether the way the site wraps a buyer's payment. Deployed and called in a run's
/// simulation only, before the broadcast opens, and never sent anywhere.
contract WethWrapProbe {
    function wrap(address weth) external returns (bool) {
        uint256 held = IWrappedEther(weth).balanceOf(address(this));
        IWrappedEther(weth).deposit{ value: 1 }();
        return IWrappedEther(weth).balanceOf(address(this)) == held + 1;
    }
}

/// Opens the Base rail: the quote-fee generation Robinhood Chain runs today (`LaunchpadFactory`,
/// `QuoteFeeFactory` at the fee rule's creator share of zero, `QuoteFeeHook`, `QuoteFeeRouter`, a
/// dedicated `QuoteRegistry`, and the lens and launch router built against the hook), deployed
/// with `DeployArc.s.sol`'s per-network staging and record discipline. The holder-rewards factory
/// is `DeployHolderRewards.s.sol`'s, run once this record exists, as on the other two rails.
///
/// The wiring is Robinhood's quote-fee generation as it stands on 4663: the token factory's
/// treasury is a `QuoteFeeRouter` that sends 70% of every fee to the buyback and the rest to the
/// Safe, the Safe is the router's guardian, the hook admits the token factory, and both factories
/// read the one registry, whose ETH row is seeded here. Everything the deployer owns is handed to
/// the owner through its two-step transfer, and the owner's half of each (`acceptOwnership`,
/// and on Base Sepolia the test coin's row) is printed as the calls the Safe still has to send.
///
///   BASE_POOL_MANAGER    the network's Uniswap v4 PoolManager, refused unless it is the one
///                        `networkFor` names
///   BASE_TREASURY        the collection factory's treasury: launch fees and the protocol's cut of
///                        every standalone drop's mints
///   BASE_BUYBACK         the router's buyback, which receives 70% of every trade fee
///   BASE_SAFE            the router's Safe, which receives the rest, and its guardian
///   BASE_REVEAL_SIGNER   the reveal and dev-buy signer both factories carry
///   BASE_FACTORY_OWNER   who every two-step handoff is opened to
///   BASE_ASSET_ORIGIN    the HTTPS origin serving collection documents, no trailing slash
///   SOURCE_COMMIT        the 40-character revision the record names as the source
///   BASE_QUOTE_FEE_HOOK  a hook already on the network to reuse instead of mining one
///   BASE_ALLOW_NEW_QUOTE_FEE_HOOK  true to mine a hook while the record already names one
///   ALLOW_MAINNET_DEPLOY must be true to broadcast on 8453
///   FOUNDRY_PROFILE      must be base to broadcast
///
/// Build and run it under `FOUNDRY_PROFILE=base`. The default profile hashes solc's metadata into
/// the bytecode, and that metadata carries the checkout's path, so the same revision built at two
/// paths mines two hooks and verifies against nothing; a broadcast from such a build, or under any
/// other profile, is refused.
///
/// The deployer is whichever sender forge runs as. No environment variable overrides it.
contract DeployBase is Script {
    uint256 internal constant BASE_MAINNET = 8453;
    uint256 internal constant BASE_SEPOLIA = 84532;
    /// The OP-stack predeploy, the same address on both networks. A buyer pays ETH and the site
    /// wraps it; every figure is shown in ETH.
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;
    /// Mining against the canonical proxy makes the hook's address a function of its creation
    /// code and salt alone, so an unchanged rerun lands on the hook already there.
    address internal constant CANONICAL_CREATE2 = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 internal constant QUOTE_FEE_HOOK_FLAGS = 0x2ACC;
    uint160 internal constant HOOK_FLAG_MASK = uint160((1 << 14) - 1);
    /// Robinhood's router split, kept: 70% of every fee to the buyback, 30% to the Safe.
    uint256 internal constant BURN_SHARE_BPS = 7_000;
    /// What one ether is worth in test coins, which sizes the test coin's row off the ETH row.
    uint256 internal constant TEST_COINS_PER_ETH = 1_000;
    bytes4 internal constant ACCEPT_OWNERSHIP = Ownable2Step.acceptOwnership.selector;
    string public constant HOOK_OVERRIDE_HINT =
        "Base already has a hook: reuse it with BASE_QUOTE_FEE_HOOK, or set BASE_ALLOW_NEW_QUOTE_FEE_HOOK=true to mine another";

    error NotABaseNetwork(uint256 chainId);
    error MainnetNotAuthorized();
    error SourceRevisionRequired();
    error AddressRequired(string role);
    error AssetOriginRequired();
    error BuybackIsTheSafe();
    error NotTheNetworksPoolManager(address supplied, address expected);
    error InfrastructureMissing(address target);
    error WethUnavailable();
    error HookAddressInvalid(address hook);
    error HookPoolManagerMismatch(address hook);
    error HookDeployFailed();
    error WiringFailed(string what);
    error BuildNotReproducible();
    error NotTheBaseProfile(string profile);

    /// What differs between the two networks: where the committed record lives, where a run
    /// stages its own, the PoolManager every hook and router is bound to, the row the registry
    /// opens with, and whether the run creates the test coin. `ops/base/network.mjs` carries the
    /// same figures; the verifier reads the live row off the chain and holds it to them.
    struct Network {
        string name;
        string recordPath;
        string stagingPath;
        address poolManager;
        IQuoteRegistry.QuoteEconomics row;
        bool testCoin;
    }

    struct Config {
        address poolManager;
        address treasury;
        address buyback;
        address safe;
        address signer;
        address owner;
        string assetOrigin;
        string sourceRevision;
        address hook;
        bool allowNewHook;
    }

    struct Deployed {
        LaunchpadFactory collectionFactory;
        QuoteFeeFactory tokenFactory;
        QuoteFeeRouter feeRouter;
        QuoteRegistry registry;
        QuoteFeeHook hook;
        LaunchLens lens;
        LaunchRouter launchRouter;
        BaseTestCoin testCoin;
    }

    /// One call the owner still has to send, in the order they have to go out.
    struct OwnerCall {
        address to;
        bytes data;
        string what;
    }

    Deployed internal d;
    address internal deployer;
    address internal create2Deployer;
    bytes32 internal hookSalt;
    /// A reuse run mines nothing, and a zero salt beside a real hook address would re-derive some
    /// other address entirely, so the salt is recorded only when this run mined one.
    bool internal hookMined;
    /// True when this run could admit the token factory on the hook. A reused hook already owned
    /// by the final owner cannot be wired here, and the owner's call is listed instead.
    bool internal launchpadAdmitted;
    OwnerCall[] public ownerCalls;
    /// The record this run produced, kept so a test can read back what a broadcast would stage.
    string public record;

    function networkFor(uint256 chainId) public pure virtual returns (Network memory) {
        if (chainId == BASE_MAINNET) {
            // Robinhood's quote-fee WETH row on 0xEC15F388, unchanged: 4.6725, 3.738 and 1.4952
            // ETH, the Pons shape at 89% (DeployQuoteFeeFactory.s.sol's `wethEconomics`).
            return Network({
                name: "base-mainnet",
                recordPath: "./deployments/base-mainnet.json",
                stagingPath: "./deployments/base-mainnet.pending.json",
                poolManager: 0x498581fF718922c3f8e6A244956aF099B2652b2b,
                row: IQuoteRegistry.QuoteEconomics({
                    phantomQuote: 1_607_988_732_394_366_198,
                    graduationThreshold: 1_596_000_000_000_000_000,
                    decimals: 18,
                    minPriceQuote: 1_000_000_000_000_000,
                    standalonePhantomQuote: 1_607_988_732_394_366_198
                }),
                testCoin: false
            });
        }
        if (chainId == BASE_SEPOLIA) {
            // The same shape at 0.005 ETH, so faucet ether graduates a launch.
            return Network({
                name: "base-sepolia",
                recordPath: "./deployments/base-sepolia.json",
                stagingPath: "./deployments/base-sepolia.pending.json",
                poolManager: 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408,
                row: IQuoteRegistry.QuoteEconomics({
                    phantomQuote: 6_250_000_000_000_000,
                    graduationThreshold: 5_000_000_000_000_000,
                    decimals: 18,
                    minPriceQuote: 1_000_000_000_000,
                    standalonePhantomQuote: 2_000_000_000_000_000
                }),
                testCoin: true
            });
        }
        revert NotABaseNetwork(chainId);
    }

    /// The test coin's row: the network's ETH row at a thousand coins to the ether, so a launch
    /// priced in it has exactly the shape of one priced in ETH.
    function coinRow(IQuoteRegistry.QuoteEconomics memory eth)
        public
        pure
        returns (IQuoteRegistry.QuoteEconomics memory row)
    {
        row.phantomQuote = eth.phantomQuote * TEST_COINS_PER_ETH;
        row.graduationThreshold = eth.graduationThreshold * TEST_COINS_PER_ETH;
        row.decimals = 18;
        row.minPriceQuote = eth.minPriceQuote * TEST_COINS_PER_ETH;
        row.standalonePhantomQuote = eth.standalonePhantomQuote * TEST_COINS_PER_ETH;
    }

    /// Mainnet takes the explicit flag, and only for a broadcast: a simulation sends nothing, and
    /// the fork suite deploys through this script without one.
    function guardBroadcast(uint256 chainId, bool broadcasting, bool allowMainnet) public pure {
        if (chainId == BASE_MAINNET && broadcasting && !allowMainnet) {
            revert MainnetNotAuthorized();
        }
    }

    /// A broadcast goes out from the base profile's build and no other. A build carrying solc's
    /// metadata hash is refused whatever it claims to be, because that hash moves with the
    /// checkout's path. The profile is held by name as well: `snapshot` and `bridge` drop the hash
    /// too but resolve imports their own way, and a record naming either is one the verifier
    /// refuses only after the deploy has been paid for.
    function guardBuild(bool broadcasting, bytes memory hookCreationCode, string memory profile)
        public
        pure
    {
        if (!broadcasting) return;
        if (!withoutMetadataHash(hookCreationCode)) revert BuildNotReproducible();
        if (keccak256(bytes(profile)) != keccak256("base")) revert NotTheBaseProfile(profile);
    }

    /// Whether a build left solc's metadata hash out of the bytecode: its trailer is then the
    /// compiler version alone, `{"solc": <3 bytes>}` in ten bytes of CBOR and a two-byte length.
    function withoutMetadataHash(bytes memory code) public pure returns (bool) {
        uint256 n = code.length;
        if (n < 12 || code[n - 2] != 0x00 || code[n - 1] != 0x0a) return false;
        return code[n - 12] == 0xa1 && code[n - 11] == 0x64 && code[n - 10] == "s"
            && code[n - 9] == "o" && code[n - 8] == "l" && code[n - 7] == "c" && code[n - 6] == 0x43;
    }

    function configFromEnv() public view returns (Config memory c) {
        c.poolManager = vm.envAddress("BASE_POOL_MANAGER");
        c.treasury = vm.envAddress("BASE_TREASURY");
        c.buyback = vm.envAddress("BASE_BUYBACK");
        c.safe = vm.envAddress("BASE_SAFE");
        c.signer = vm.envAddress("BASE_REVEAL_SIGNER");
        c.owner = vm.envAddress("BASE_FACTORY_OWNER");
        c.assetOrigin = vm.envString("BASE_ASSET_ORIGIN");
        c.sourceRevision = vm.envString("SOURCE_COMMIT");
        c.hook = vm.envOr("BASE_QUOTE_FEE_HOOK", address(0));
        c.allowNewHook = vm.envOr("BASE_ALLOW_NEW_QUOTE_FEE_HOOK", false);
    }

    function run() external returns (Deployed memory) {
        return deploy(configFromEnv());
    }

    /// The run itself, from a resolved `Config`, so a test drives it without the process
    /// environment, the one thing forge does not sandbox per test. The mainnet flag is still read
    /// here rather than in `run()`, so no entry point broadcasts to 8453 without it.
    function deploy(Config memory c) public returns (Deployed memory) {
        Network memory network = networkFor(block.chainid);
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        guardBroadcast(block.chainid, broadcasting, vm.envOr("ALLOW_MAINNET_DEPLOY", false));
        guardBuild(
            broadcasting,
            type(QuoteFeeHook).creationCode,
            vm.envOr("FOUNDRY_PROFILE", string("default"))
        );
        _preflight(c, network);

        vm.startBroadcast();
        deployer = tx.origin;
        d.registry = new QuoteRegistry(WETH, WETH, deployer);
        d.registry.approveQuote(WETH, network.row);
        d.feeRouter = new QuoteFeeRouter(IERC20(WETH), c.buyback, c.safe, c.safe, BURN_SHARE_BPS);

        d.collectionFactory = new LaunchpadFactory(WETH, c.treasury, c.signer, deployer);
        d.collectionFactory.setAssetOrigin(c.assetOrigin);
        d.collectionFactory.setQuoteRegistry(address(d.registry));

        d.tokenFactory =
            new QuoteFeeFactory(WETH, c.poolManager, address(d.feeRouter), c.signer, deployer, 0);
        d.tokenFactory.setAssetOrigin(c.assetOrigin);
        d.tokenFactory.setQuoteRegistry(address(d.registry));

        d.hook = _resolveHook(c);
        d.tokenFactory.setLaunchHook(address(d.hook));
        launchpadAdmitted = d.hook.owner() == deployer;
        if (launchpadAdmitted) d.hook.setLaunchpad(address(d.tokenFactory), true);
        d.lens = new LaunchLens(ILaunchHook(address(d.hook)));
        d.launchRouter = new LaunchRouter(
            IPoolManager(c.poolManager), ILaunchHook(address(d.hook)), IAllowanceTransfer(PERMIT2)
        );
        if (network.testCoin) d.testCoin = new BaseTestCoin();

        if (c.owner != deployer) {
            d.collectionFactory.transferOwnership(c.owner);
            d.tokenFactory.transferOwnership(c.owner);
            d.registry.transferOwnership(c.owner);
            if (d.hook.owner() == deployer) d.hook.transferOwnership(c.owner);
        }
        vm.stopBroadcast();

        _check(c);
        _listOwnerCalls(c, network);
        _record(c, network);
        return d;
    }

    /// Every check that can be made before a transaction leaves. The manager, the WETH and the
    /// hook are wired immutably into contracts that cannot be redeployed without stranding every
    /// market on them, so each is identified by what it answers rather than by having code.
    function _preflight(Config memory c, Network memory network) private {
        if (!_isRevision(c.sourceRevision)) revert SourceRevisionRequired();
        if (bytes(c.assetOrigin).length == 0) revert AssetOriginRequired();
        if (c.treasury == address(0)) revert AddressRequired("treasury");
        if (c.buyback == address(0)) revert AddressRequired("buyback");
        if (c.safe == address(0)) revert AddressRequired("safe");
        if (c.signer == address(0)) revert AddressRequired("reveal signer");
        if (c.owner == address(0)) revert AddressRequired("owner");
        // `QuoteFeeRouter` refuses this too, but mid-broadcast, after the registry is on chain.
        if (c.buyback == c.safe) revert BuybackIsTheSafe();
        if (c.poolManager != network.poolManager) {
            revert NotTheNetworksPoolManager(c.poolManager, network.poolManager);
        }
        address[5] memory infrastructure =
            [c.poolManager, PERMIT2, MULTICALL3, CANONICAL_CREATE2, WETH];
        for (uint256 i = 0; i < infrastructure.length; i++) {
            if (infrastructure[i].code.length == 0) {
                revert InfrastructureMissing(infrastructure[i]);
            }
        }
        IPoolManager(c.poolManager).extsload(bytes32(0));
        // Wrapped in the simulation and never broadcast: the wrap the site sends for every buyer
        // has to work before a factory is bound to this token for good.
        if (IWrappedEther(WETH).decimals() != 18) revert WethUnavailable();
        WethWrapProbe probe = new WethWrapProbe();
        vm.deal(address(probe), 1);
        if (!probe.wrap(WETH)) revert WethUnavailable();

        if (c.hook != address(0)) {
            if (c.hook.code.length == 0) revert InfrastructureMissing(c.hook);
            if (uint160(c.hook) & HOOK_FLAG_MASK != QUOTE_FEE_HOOK_FLAGS) {
                revert HookAddressInvalid(c.hook);
            }
            if (address(QuoteFeeHook(payable(c.hook)).POOL_MANAGER()) != c.poolManager) {
                revert HookPoolManagerMismatch(c.hook);
            }
        } else {
            require(
                _recordedHook(network.recordPath) == address(0) || c.allowNewHook,
                HOOK_OVERRIDE_HINT
            );
        }
    }

    /// The hook this rail runs on: the one `BASE_QUOTE_FEE_HOOK` names, or a freshly mined one
    /// owned by the deployer, which admits the token factory and then hands itself over with the
    /// rest. Nothing is sent when a hook is already at the mined address: a CREATE2 address is a
    /// function of the deployer, the salt and the creation code, so a contract there was made from
    /// this exact code, and deploying anyway is a collision that burns the whole frame.
    function _resolveHook(Config memory c) private returns (QuoteFeeHook) {
        create2Deployer = CANONICAL_CREATE2;
        if (c.hook != address(0)) return QuoteFeeHook(payable(c.hook));

        bytes memory initcode = abi.encodePacked(
            type(QuoteFeeHook).creationCode, abi.encode(IPoolManager(c.poolManager), deployer)
        );
        (address expected, bytes32 salt) =
            HookMiner.find(CANONICAL_CREATE2, QUOTE_FEE_HOOK_FLAGS, initcode);
        hookSalt = salt;
        hookMined = true;
        if (expected.code.length == 0) {
            (bool ok,) = CANONICAL_CREATE2.call(abi.encodePacked(salt, initcode));
            if (!ok || expected.code.length == 0) revert HookDeployFailed();
        }
        return QuoteFeeHook(payable(expected));
    }

    /// No launch is possible unless these hold, and each would otherwise fail silently at the
    /// first launch rather than here.
    function _check(Config memory c) private view {
        if (uint160(address(d.hook)) & HOOK_FLAG_MASK != QUOTE_FEE_HOOK_FLAGS) {
            revert HookAddressInvalid(address(d.hook));
        }
        if (d.tokenFactory.launchHook() != address(d.hook)) revert WiringFailed("launch hook");
        if (launchpadAdmitted && !d.hook.allowedLaunchpad(address(d.tokenFactory))) {
            revert WiringFailed("launchpad admission");
        }
        if (
            d.collectionFactory.quoteRegistry() != address(d.registry)
                || d.tokenFactory.quoteRegistry() != address(d.registry)
        ) revert WiringFailed("quote registry");
        if (!d.registry.approvedQuote(WETH)) revert WiringFailed("ETH row");
        if (d.tokenFactory.treasury() != address(d.feeRouter)) revert WiringFailed("fee router");
        if (d.collectionFactory.treasury() != c.treasury) revert WiringFailed("treasury");
        if (d.tokenFactory.LP_FEE_CREATOR_BPS() != 0) revert WiringFailed("creator fee share");
        if (
            d.feeRouter.BUYBACK() != c.buyback || d.feeRouter.SAFE() != c.safe
                || d.feeRouter.GUARDIAN() != c.safe
                || d.feeRouter.BURN_SHARE_BPS() != BURN_SHARE_BPS
        ) revert WiringFailed("router split");
    }

    /// The owner's half of every handoff this run opened, in the order the owner has to send
    /// them. The test coin's row goes last because it is the registry's new owner that approves
    /// it, so it cannot precede the registry's acceptance.
    function _listOwnerCalls(Config memory c, Network memory network) private {
        delete ownerCalls;
        _owedAcceptance(address(d.collectionFactory), c.owner, "accept LaunchpadFactory");
        _owedAcceptance(address(d.tokenFactory), c.owner, "accept QuoteFeeFactory");
        _owedAcceptance(address(d.registry), c.owner, "accept QuoteRegistry");
        _owedAcceptance(address(d.hook), c.owner, "accept QuoteFeeHook");
        // A reused hook this run could not wire. Its owner sends this, which is the owner above
        // whenever the hook came from an earlier run of this script.
        if (!launchpadAdmitted) {
            ownerCalls.push(
                OwnerCall({
                    to: address(d.hook),
                    data: abi.encodeCall(
                        QuoteFeeHook.setLaunchpad, (address(d.tokenFactory), true)
                    ),
                    what: "admit QuoteFeeFactory on the hook"
                })
            );
        }
        if (network.testCoin) {
            ownerCalls.push(
                OwnerCall({
                    to: address(d.registry),
                    data: abi.encodeCall(
                        QuoteRegistry.approveQuote, (address(d.testCoin), coinRow(network.row))
                    ),
                    what: "approve the test coin's row"
                })
            );
        }
    }

    function _owedAcceptance(address target, address owner, string memory what) private {
        if (Ownable2Step(target).pendingOwner() != owner) return;
        ownerCalls.push(
            OwnerCall({ to: target, data: abi.encodeWithSelector(ACCEPT_OWNERSHIP), what: what })
        );
    }

    function ownerCallCount() external view returns (uint256) {
        return ownerCalls.length;
    }

    function _record(Config memory c, Network memory network) private {
        // Forge keys its serializer buffers by id for the life of the process, so a fixed id
        // would carry one run's keys into the next run's record in a suite that runs this twice.
        string memory key = string.concat("base:", vm.toString(vm.randomUint()));
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeString(key, "network", network.name);
        vm.serializeBool(key, "verified", false);
        vm.serializeBool(key, "rehearsed", false);
        vm.serializeString(key, "sourceRevision", c.sourceRevision);
        vm.serializeString(key, "compiler", "0.8.36");
        vm.serializeString(key, "assetOrigin", c.assetOrigin);
        vm.serializeBool(key, "viaIR", false);
        vm.serializeString(key, "evmVersion", "cancun");
        vm.serializeUint(key, "optimizerRuns", 1500);
        // What the build that produced these bytes was, read off the build rather than assumed.
        // A reproducer builds with the same profile or reproduces nothing.
        vm.serializeString(
            key,
            "bytecodeHash",
            withoutMetadataHash(type(QuoteFeeHook).creationCode) ? "none" : "ipfs"
        );
        vm.serializeString(key, "foundryProfile", vm.envOr("FOUNDRY_PROFILE", string("default")));
        vm.serializeAddress(key, "owner", c.owner);
        vm.serializeAddress(key, "deployer", deployer);
        // The hook is the one address on the rail no getter can vouch for. Its deployer and salt
        // are what let anyone re-derive it from this revision's creation code.
        vm.serializeAddress(key, "create2Deployer", create2Deployer);
        if (hookMined) vm.serializeBytes32(key, "quoteFeeHookSalt", hookSalt);
        vm.serializeBool(key, "launchpadAdmitted", launchpadAdmitted);
        vm.serializeAddress(key, "treasury", c.treasury);
        vm.serializeAddress(key, "quoteFeeBuyback", c.buyback);
        vm.serializeAddress(key, "platformSigner", c.signer);
        vm.serializeAddress(key, "quote", WETH);
        // The quote wraps the chain's own ether one for one, so a buyer pays ETH and every figure
        // is shown in ETH.
        vm.serializeBool(key, "nativeWrap", true);
        vm.serializeAddress(key, "poolManager", c.poolManager);
        vm.serializeAddress(key, "permit2", PERMIT2);
        vm.serializeAddress(key, "multicall3", MULTICALL3);
        vm.serializeAddress(key, "launchpadFactory", address(d.collectionFactory));
        vm.serializeAddress(key, "quoteFeeFactory", address(d.tokenFactory));
        vm.serializeAddress(key, "quoteFeeRouter", address(d.feeRouter));
        vm.serializeAddress(key, "quoteRegistry", address(d.registry));
        vm.serializeAddress(key, "quoteFeeHook", address(d.hook));
        vm.serializeAddress(key, "launchLens", address(d.lens));
        if (network.testCoin) vm.serializeAddress(key, "testCoin", address(d.testCoin));
        record = vm.serializeAddress(key, "launchRouter", address(d.launchRouter));
        console2.log(record);
        _printOwnerCalls(c, network);
        // Staged beside the record, never over it: this runs once in simulation before anything
        // is broadcast, so a redeploy that then hangs or reverts on chain would otherwise have
        // replaced the only file naming the live rail. ops/base/deploy.sh moves it into place
        // once the chain has taken every transaction.
        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) return;
        vm.writeJson(record, network.stagingPath);
    }

    function _printOwnerCalls(Config memory c, Network memory network) private view {
        if (ownerCalls.length == 0) return;
        console2.log("Owed by the owner", c.owner, "in this order:");
        for (uint256 i = 0; i < ownerCalls.length; i++) {
            console2.log(
                string.concat(
                    "  ops/base/safe-exec.sh --chain ",
                    network.name,
                    " --to ",
                    vm.toString(ownerCalls[i].to),
                    " --data ",
                    vm.toString(ownerCalls[i].data),
                    "   # ",
                    ownerCalls[i].what
                )
            );
        }
    }

    /// The hook the committed record already names, or zero before the first deployment. The
    /// existence check is not redundant with the `try`: `vm.readFile` reverts while its argument
    /// is being evaluated, before the call the `try` guards.
    function _recordedHook(string memory path) private view returns (address) {
        if (!vm.exists(path)) return address(0);
        try vm.parseJsonAddress(vm.readFile(path), ".quoteFeeHook") returns (address prior) {
            return prior;
        } catch {
            return address(0);
        }
    }

    function _isRevision(string memory revision) private pure returns (bool) {
        bytes memory raw = bytes(revision);
        if (raw.length != 40) return false;
        for (uint256 i = 0; i < raw.length; i++) {
            bytes1 ch = raw[i];
            if (!((ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f"))) return false;
        }
        return true;
    }
}
