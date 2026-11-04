// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { EtherCollectionDeployer } from "../src/ether/EtherCollectionDeployer.sol";
import { EtherLaunchpadFactory } from "../src/ether/EtherLaunchpadFactory.sol";

/// Opens the Buoy generation of standalone drops: an `EtherLaunchpadFactory` whose collections
/// are ERC-8426 wallet passes (`docs/plans/2026-11-01-wallet-pass.md`, P1). It is the live drop
/// factory again, settings copied from the one it succeeds, plus the pass origin that makes every
/// collection it creates resolve `passURI` on the Ripples API. `docs/buoy-deploy.md` has the
/// command and the verification steps.
///
/// What the broadcast does, in order:
///   1. forge deploys `EtherCollectionDeployer`, the library the factory delegates collection
///      creation to, and links it (it appears in the broadcast record's `libraries`).
///   2. `new EtherLaunchpadFactory(treasury, platformSigner, broadcaster, quoteRegistry,
///      assetOrigin, launchFee, defaultProtocolFeeBps)`, every value the predecessor's unless an
///      environment override names another. The constructor already takes the asset origin, so
///      there is no separate `setAssetOrigin` call to make.
///   3. `setPassOrigin(PASS_ORIGIN)`, and `setPassIssuer(PASS_ISSUER)` when one is given.
///   4. `transferOwnership(FACTORY_OWNER)`: the Ownable2Step handoff opens, and the new owner
///      (the Safe) finishes it with `acceptOwnership`. Until then the broadcaster still owns the
///      factory, which is why every setting is made before this step.
///
/// Environment:
///   V2_FACTORY         the `EtherLaunchpadFactory` to copy. Defaults to the live one on 4663,
///                      0x30F572CCb4713F562F239CDdF644CDFB0251ca39; required elsewhere. A factory
///                      of the WETH generation (`QUOTE()` not zero) is refused: this script
///                      reproduces the ether generation only.
///   PASS_ORIGIN        required. HTTPS, no trailing slash; a path prefix is fine. Collections
///                      resolve `<PASS_ORIGIN>/pass/eip155/<chainId>/<collection>/<id>`, so the
///                      Ripples API is `https://api.ripples.run/v1`.
///   PASS_ISSUER        optional. The ERC-8426 issuer JSON every collection answers from
///                      `passIssuer()`. Unset leaves it for the owner to publish later.
///   FACTORY_OWNER      who the two-step handoff opens to. Defaults to the predecessor's owner.
///                      Equal to the broadcaster means no handoff.
///   TREASURY, PLATFORM_SIGNER, QUOTE_REGISTRY, ASSET_ORIGIN, LAUNCH_FEE, DEFAULT_PROTOCOL_FEE_BPS
///                      overrides for the copied settings. Unset copies the predecessor's.
///   ALLOW_MAINNET_DEPLOY  must be true to broadcast on chain 4663.
contract DeployBuoyFactory is Script {
    uint256 internal constant RH_MAINNET = 4663;
    /// The ether generation's drop factory on 4663 (`etherLaunchpadFactory` in deployments.json).
    address internal constant RH_MAINNET_V2 = 0x30F572CCb4713F562F239CDdF644CDFB0251ca39;

    struct Config {
        address v2;
        string passOrigin;
        string passIssuer;
        address owner;
        address treasury;
        address platformSigner;
        address quoteRegistry;
        string assetOrigin;
        uint256 launchFee;
        uint96 defaultProtocolFeeBps;
        bool allowMainnet;
    }

    error MainnetNotAuthorized();
    error PredecessorRequired();
    error NoCodeAt(address target);
    /// `V2_FACTORY` is not an ether-generation factory: its default quote is a token.
    error NotTheEtherGeneration(address factory, address quote);
    error PassOriginRequired();

    function run() external returns (EtherLaunchpadFactory v3) {
        return _run(_configFromEnv());
    }

    /// Reads the environment, then fills every unset setting from the predecessor on chain.
    function _configFromEnv() internal view virtual returns (Config memory c) {
        c.v2 = vm.envOr("V2_FACTORY", block.chainid == RH_MAINNET ? RH_MAINNET_V2 : address(0));
        c.passOrigin = vm.envOr("PASS_ORIGIN", string(""));
        c.passIssuer = vm.envOr("PASS_ISSUER", string(""));
        c.owner = vm.envOr("FACTORY_OWNER", address(0));
        c.treasury = vm.envOr("TREASURY", address(0));
        c.platformSigner = vm.envOr("PLATFORM_SIGNER", address(0));
        c.quoteRegistry = vm.envOr("QUOTE_REGISTRY", address(0));
        c.assetOrigin = vm.envOr("ASSET_ORIGIN", string(""));
        c.launchFee = vm.envOr("LAUNCH_FEE", type(uint256).max);
        c.defaultProtocolFeeBps = uint96(vm.envOr("DEFAULT_PROTOCOL_FEE_BPS", type(uint256).max));
        c.allowMainnet = vm.envOr("ALLOW_MAINNET_DEPLOY", false);
    }

    function _run(Config memory c) internal returns (EtherLaunchpadFactory v3) {
        if (bytes(c.passOrigin).length == 0) revert PassOriginRequired();
        if (c.v2 == address(0)) revert PredecessorRequired();
        if (c.v2.code.length == 0) revert NoCodeAt(c.v2);
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && block.chainid == RH_MAINNET && !c.allowMainnet) {
            revert MainnetNotAuthorized();
        }

        EtherLaunchpadFactory v2 = EtherLaunchpadFactory(c.v2);
        address quote = v2.QUOTE();
        if (quote != address(0)) revert NotTheEtherGeneration(c.v2, quote);
        if (c.treasury == address(0)) c.treasury = v2.treasury();
        if (c.platformSigner == address(0)) c.platformSigner = v2.platformSigner();
        if (c.quoteRegistry == address(0)) c.quoteRegistry = v2.quoteRegistry();
        if (bytes(c.assetOrigin).length == 0) c.assetOrigin = v2.assetOrigin();
        if (c.launchFee == type(uint256).max) c.launchFee = v2.launchFee();
        if (c.defaultProtocolFeeBps == type(uint96).max) {
            c.defaultProtocolFeeBps = v2.defaultProtocolFeeBps();
        }
        if (c.owner == address(0)) c.owner = v2.owner();
        if (c.quoteRegistry.code.length == 0) revert NoCodeAt(c.quoteRegistry);

        // The account forge signs with, as `Deploy.s.sol` reads it.
        address broadcaster = tx.origin;
        vm.startBroadcast();
        // The broadcaster owns the factory long enough to publish the pass origin and the
        // issuer; the constructor already carries everything else.
        v3 = new EtherLaunchpadFactory(
            c.treasury,
            c.platformSigner,
            broadcaster,
            c.quoteRegistry,
            c.assetOrigin,
            c.launchFee,
            c.defaultProtocolFeeBps
        );
        v3.setPassOrigin(c.passOrigin);
        if (bytes(c.passIssuer).length != 0) v3.setPassIssuer(c.passIssuer);
        if (c.owner != broadcaster) v3.transferOwnership(c.owner);
        vm.stopBroadcast();

        console2.log("chainId", block.chainid);
        console2.log("predecessor (V2_FACTORY)", c.v2);
        console2.log("buoyLaunchpadFactory (V3)", address(v3));
        console2.log("etherCollectionDeployer (library)", address(EtherCollectionDeployer));
        console2.log("broadcaster / current owner", broadcaster);
        console2.log("pendingOwner (accepts with acceptOwnership)", v3.pendingOwner());
        console2.log("treasury", c.treasury);
        console2.log("platformSigner", c.platformSigner);
        console2.log("quoteRegistry", c.quoteRegistry);
        console2.log("assetOrigin", c.assetOrigin);
        console2.log("passOrigin", c.passOrigin);
        console2.log("passIssuer", bytes(c.passIssuer).length == 0 ? "(unset)" : c.passIssuer);
        console2.log("launchFee (wei)", c.launchFee);
        console2.log("defaultProtocolFeeBps", c.defaultProtocolFeeBps);
        console2.log("factoryCodehash");
        console2.logBytes32(address(v3).codehash);
    }
}
