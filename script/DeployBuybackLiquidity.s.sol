// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PositionManagerWiring } from "./PositionManagerWiring.sol";
import { BuybackLiquidity } from "../src/BuybackLiquidity.sol";
import { QuoteFeeRouter } from "../src/QuoteFeeRouter.sol";
import { EtherFeeRouter } from "../src/ether/EtherFeeRouter.sol";
import { ILaunchHook, LaunchState, Phase } from "../src/hook/interfaces/ILaunchHook.sol";
import { ILaunchPositionManager } from "../src/interfaces/ILaunchPositionManager.sol";

/// Deploys the buyback-to-liquidity set on Robinhood Chain: `BuybackLiquidity` (owner = the
/// Safe, keeper = the fee job's signer) and the two fee routers that feed it, 70% buyback / 30%
/// Safe, one for WETH-quoted factories and one for ETH-quoted ones. Pointing the factories at
/// the routers is the Safe's step, done by the kit after this script.
///
///   ALLOW_MAINNET_DEPLOY=true forge script script/DeployBuybackLiquidity.s.sol \
///     --rpc-url rh_mainnet --broadcast
///
/// The PositionManager is the canonical one for the chain (PositionManagerWiring). POOL_MANAGER,
/// LAUNCH_HOOK, WETH, TREASURY and KEEPER default to the record's poolManager, launchHook, weth,
/// treasury and graduationKeeper; RIPPLES_TOKEN to $RIPPLES on mainnet; SHARE_BPS to 7000. Each
/// can be set in the environment instead.
contract DeployBuybackLiquidity is Script {
    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    int24 internal constant TICK_SPACING = 200;
    string internal constant DEPLOYMENTS = "./deployments.json";
    address internal constant MAINNET_RIPPLES = 0xC465130Ac047cc363D3839b4DE1C8F35Cf8aE9fd;

    struct Config {
        address poolManager;
        address positionManager;
        address launchHook;
        address weth;
        address token;
        address treasury;
        address keeper;
        uint256 shareBps;
    }

    struct Deployed {
        BuybackLiquidity buyback;
        QuoteFeeRouter quoteRouter;
        EtherFeeRouter etherRouter;
    }

    error MainnetDeployNotAllowed();
    error UnknownChain(uint256 chainId);
    error NoPositionManager();
    error LiveMarketNotLocked(PoolId poolId, Phase phase);
    error Misconfigured(string what);

    function run() external returns (Deployed memory d) {
        Config memory c = config();
        _preflight(c);
        vm.startBroadcast();
        d = deploy(c);
        vm.stopBroadcast();
        _check(d, c);
        _record(d);
        console2.log("BuybackLiquidity", address(d.buyback));
        console2.log("QuoteFeeRouter (WETH factories)", address(d.quoteRouter));
        console2.log("EtherFeeRouter (ETH factories)", address(d.etherRouter));
        console2.log("locked pool id");
        console2.logBytes32(PoolId.unwrap(d.buyback.lockedPoolId()));
    }

    function config() public view returns (Config memory c) {
        if (block.chainid != RH_MAINNET && block.chainid != RH_TESTNET) {
            revert UnknownChain(block.chainid);
        }
        c.poolManager = vm.envOr("POOL_MANAGER", _recordedAddress("poolManager"));
        c.positionManager = PositionManagerWiring.requiredManager();
        c.launchHook = vm.envOr("LAUNCH_HOOK", _recordedAddress("launchHook"));
        c.weth = vm.envOr("WETH", _recordedAddress("weth"));
        c.token = vm.envOr(
            "RIPPLES_TOKEN", block.chainid == RH_MAINNET ? MAINNET_RIPPLES : address(0)
        );
        c.treasury = vm.envOr("TREASURY", _recordedAddress("treasury"));
        c.keeper = vm.envOr("KEEPER", _recordedAddress("graduationKeeper"));
        c.shareBps = vm.envOr("SHARE_BPS", uint256(7_000));
    }

    function deploy(Config memory c) public returns (Deployed memory d) {
        d.buyback = new BuybackLiquidity(
            IPoolManager(c.poolManager),
            ILaunchPositionManager(c.positionManager),
            ILaunchHook(c.launchHook),
            IERC20(c.weth),
            IERC20(c.token),
            TICK_SPACING,
            c.treasury,
            c.keeper
        );
        d.quoteRouter = new QuoteFeeRouter(
            IERC20(c.weth), address(d.buyback), c.treasury, c.treasury, c.shareBps
        );
        d.etherRouter =
            new EtherFeeRouter(c.weth, address(d.buyback), c.treasury, c.treasury, c.shareBps);
    }

    function _preflight(Config memory c) private view {
        if (
            block.chainid == RH_MAINNET && vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)
        ) revert MainnetDeployNotAllowed();
        if (c.positionManager == address(0)) revert NoPositionManager();
        if (c.poolManager == address(0)) revert Misconfigured("poolManager");
        if (c.launchHook == address(0)) revert Misconfigured("launchHook");
        if (c.weth == address(0)) revert Misconfigured("weth");
        if (c.token == address(0)) revert Misconfigured("RIPPLES_TOKEN");
        if (c.treasury == address(0)) revert Misconfigured("treasury");
        if (c.keeper == address(0)) revert Misconfigured("keeper");
        if (c.shareBps > 10_000) revert Misconfigured("shareBps");
        // The live market has to be a Locked pool on this hook, or `cap()` reverts and no run
        // can size a buy.
        PoolId id = _livePoolId(c);
        LaunchState memory state = ILaunchHook(c.launchHook).stateOf(id);
        if (state.phase != Phase.Locked) revert LiveMarketNotLocked(id, state.phase);
    }

    function _check(Deployed memory d, Config memory c) private view {
        if (d.buyback.owner() != c.treasury) revert Misconfigured("owner");
        if (d.buyback.keeper() != c.keeper) revert Misconfigured("keeper");
        if (d.buyback.cap() == 0) revert Misconfigured("cap");
        if (d.quoteRouter.BUYBACK() != address(d.buyback)) revert Misconfigured("quoteRouter");
        if (d.etherRouter.BUYBACK() != address(d.buyback)) revert Misconfigured("etherRouter");
    }

    function _livePoolId(Config memory c) private pure returns (PoolId) {
        (address c0, address c1) = c.weth < c.token ? (c.weth, c.token) : (c.token, c.weth);
        return PoolId.wrap(
            keccak256(abi.encode(c0, c1, uint24(0), TICK_SPACING, c.launchHook))
        );
    }

    function _record(Deployed memory d) private {
        string memory network = _networkKey();
        if (
            bytes(network).length == 0 || !vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
                || !vm.envOr("WRITE_DEPLOYMENTS", true)
        ) return;
        string memory prefix = string.concat(".", network, ".");
        vm.writeJson(
            vm.toString(address(d.buyback)), DEPLOYMENTS, string.concat(prefix, "buybackLiquidity")
        );
        vm.writeJson(
            vm.toString(address(d.quoteRouter)),
            DEPLOYMENTS,
            string.concat(prefix, "buybackLiquidityQuoteRouter")
        );
        vm.writeJson(
            vm.toString(address(d.etherRouter)),
            DEPLOYMENTS,
            string.concat(prefix, "buybackLiquidityEtherRouter")
        );
        vm.writeJson(
            vm.toString(PoolId.unwrap(d.buyback.lockedPoolId())),
            DEPLOYMENTS,
            string.concat(prefix, "buybackLiquidityPoolId")
        );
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
