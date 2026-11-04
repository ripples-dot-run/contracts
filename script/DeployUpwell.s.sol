// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { EtherLaunchpadFactory } from "../src/ether/EtherLaunchpadFactory.sol";
import { IPonsFactory } from "../src/upwell/IPons.sol";
import { UpwellFactory } from "../src/upwell/UpwellFactory.sol";
import { UpwellPonsVenue } from "../src/upwell/UpwellPonsVenue.sol";

/// Deploys Upwell on Robinhood Chain mainnet (docs/plans/2026-10-24-upwell.md): the Pons venue and
/// the factory, whose collection deployer library forge deploys and links in the same broadcast.
/// Pons lives on mainnet only, so no other chain is offered.
///
/// The factory takes its owner (the Safe), treasury, reveal signer, asset origin and launch fee
/// from the ether generation's drop factory as it stands, so an Upwell answers to the same people
/// as a drop. The record is read only to refuse a second deployment and is written by hand after
/// the addresses are read back (`upwellVenue`, `upwellFactory`, `upwellCollectionDeployer`,
/// `upwellDeployBlock` under `robinhoodMainnet`).
///
///   UPWELL_REPLACE=true        required when the record already names a factory
///   ALLOW_MAINNET_DEPLOY=true  required to broadcast
contract DeployUpwell is Script {
    uint256 internal constant RH_MAINNET = 4663;
    string internal constant DEPLOYMENTS = "./deployments.json";
    IPonsFactory internal constant PONS = IPonsFactory(0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e);
    IPoolManager internal constant POOL_MANAGER =
        IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    /// The ether generation's drop factory (`etherLaunchpadFactory` in the record).
    EtherLaunchpadFactory internal constant DROPS =
        EtherLaunchpadFactory(0x30F572CCb4713F562F239CDdF644CDFB0251ca39);
    /// 80% of a price buys the coin; the protocol takes a quarter of the rest, 5% of the price.
    uint96 internal constant BUY_BPS = 8_000;
    uint96 internal constant PROTOCOL_FEE_BPS = 2_500;
    uint256 internal constant MIN_PRICE = 0.001 ether;

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address factory);

    function run() external returns (UpwellPonsVenue venue, UpwellFactory factory) {
        if (block.chainid != RH_MAINNET) revert UnsupportedChain(block.chainid);
        if (!vm.envOr("UPWELL_REPLACE", false)) {
            string memory record = vm.readFile(DEPLOYMENTS);
            string memory key = ".robinhoodMainnet.upwellFactory";
            if (vm.keyExistsJson(record, key)) {
                revert AlreadyRecorded(vm.parseJsonAddress(record, key));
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
        venue = new UpwellPonsVenue(PONS, POOL_MANAGER);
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
        console2.log("upwellVenue", address(venue));
        console2.log("upwellFactory", address(factory));
        console2.log("owner", owner);
        console2.log("treasury", treasury);
        console2.log("platformSigner", signer);
        console2.log("launchFee", launchFee);
        console2.log("venueCodehash");
        console2.logBytes32(address(venue).codehash);
        console2.log("factoryCodehash");
        console2.logBytes32(address(factory).codehash);
    }
}
