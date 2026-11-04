// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { LaunchpadFactory } from "../src/LaunchpadFactory.sol";
import { IClankerFactory } from "../src/upwell/IClanker.sol";
import { UpwellClankerVenue } from "../src/upwell/UpwellClankerVenue.sol";
import { UpwellCollectionDeployer } from "../src/upwell/UpwellCollectionDeployer.sol";
import { UpwellFactory } from "../src/upwell/UpwellFactory.sol";

/// Deploys Upwell on Base mainnet for coins launched through Clanker v4
/// (docs/plans/2026-10-24-upwell.md): the Clanker venue and the factory, whose collection deployer
/// library forge deploys and links in the same broadcast. Built, deployed and verified under the
/// `base` profile, as the rest of the Base rail is:
///
///   FOUNDRY_PROFILE=base forge script script/DeployUpwellBase.s.sol --rpc-url <base>
///
/// Without `--broadcast` that is a simulation against the live chain, and it prints what the
/// broadcast would create. The factory takes its owner (the Safe), treasury, reveal signer, asset
/// origin and launch fee from the Base collection factory as it stands, so an Upwell on Base
/// answers to the same people as a drop there. The record is read only to refuse a second
/// deployment; no script may write it, so the `upwell` block it prints goes into
/// `deployments/base-mainnet.json` by hand, with the block from the broadcast's receipts.
///
///   UPWELL_REPLACE=true        required when the record already names a factory
///   ALLOW_MAINNET_DEPLOY=true  required to broadcast
contract DeployUpwellBase is Script {
    uint256 internal constant BASE_MAINNET = 8453;
    string internal constant RECORD = "./deployments/base-mainnet.json";
    IClankerFactory internal constant CLANKER =
        IClankerFactory(0xE85A59c628F7d27878ACeB4bf3b35733630083a9);
    IPoolManager internal constant POOL_MANAGER =
        IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant STATIC_HOOK = 0xb429d62f8f3bFFb98CdB9569533eA23bF0Ba28CC;
    address internal constant DYNAMIC_HOOK = 0xd60D6B218116cFd801E28F78d011a203D2b068Cc;
    /// The Base collection factory (`launchpadFactory` in the record).
    LaunchpadFactory internal constant DROPS =
        LaunchpadFactory(0x3D7cCFc9Fa4EF92aC8B1C7cE2c1EB386188EDe5d);
    /// 80% of a price buys the coin; the protocol takes a quarter of the rest, 5% of the price.
    uint96 internal constant BUY_BPS = 8_000;
    uint96 internal constant PROTOCOL_FEE_BPS = 2_500;
    uint256 internal constant MIN_PRICE = 0.001 ether;

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address factory);

    function run() external returns (UpwellClankerVenue venue, UpwellFactory factory) {
        if (block.chainid != BASE_MAINNET) revert UnsupportedChain(block.chainid);
        if (!vm.envOr("UPWELL_REPLACE", false)) {
            string memory record = vm.readFile(RECORD);
            if (vm.keyExistsJson(record, ".upwell.factory")) {
                revert AlreadyRecorded(vm.parseJsonAddress(record, ".upwell.factory"));
            }
        }
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }

        address owner = DROPS.owner();
        address treasury = DROPS.treasury();
        address signer = DROPS.platformSigner();
        string memory origin = DROPS.assetOrigin();
        uint256 launchFee = DROPS.launchFee();

        vm.startBroadcast();
        venue = new UpwellClankerVenue(CLANKER, POOL_MANAGER, WETH, STATIC_HOOK, DYNAMIC_HOOK);
        factory = new UpwellFactory(
            owner,
            address(venue),
            treasury,
            signer,
            origin,
            launchFee,
            BUY_BPS,
            PROTOCOL_FEE_BPS,
            MIN_PRICE
        );
        vm.stopBroadcast();

        console2.log("chainId", block.chainid);
        console2.log("broadcast", broadcasting);
        console2.log("owner", owner);
        console2.log("treasury", treasury);
        console2.log("platformSigner", signer);
        console2.log("assetOrigin", origin);
        console2.log("launchFee", launchFee);
        console2.log("venueCodehash");
        console2.logBytes32(address(venue).codehash);
        console2.log("factoryCodehash");
        console2.logBytes32(address(factory).codehash);
        console2.log("record block for deployments/base-mainnet.json:");
        console2.log(
            string.concat(
                '"upwell": { "factory": "',
                vm.toString(address(factory)),
                '", "venue": "',
                vm.toString(address(venue)),
                '", "collectionDeployer": "',
                vm.toString(address(UpwellCollectionDeployer)),
                '", "deployBlock": <receipt block> }'
            )
        );
    }
}
