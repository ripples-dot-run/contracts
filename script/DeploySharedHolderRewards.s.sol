// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { ILaunchHook } from "../src/hook/interfaces/ILaunchHook.sol";
import { SharedHolderDistributorFactory } from "../src/SharedHolderDistributorFactory.sol";

interface ISharedHolderHook {
    function POOL_MANAGER() external view returns (address);
}

interface ISharedHolderLaunchFactory {
    function launchHook() external view returns (address);
}

/// Deploys only the shared holder factory, bound to the hook the record names (the quote-fee
/// hook, which the ether generation registers on too). Every launch factory the record names for
/// the chain has to answer `launchHook` with that hook, or the factory would serve launches it
/// cannot see. Existing creator recipients, the first holder factory and the deployment records
/// are untouched; the record is written by hand after the addresses are read back, as every
/// record here is.
///
/// Robinhood Chain's two networks share `deployments.json` under an entry each. Base's have a file
/// each under `deployments/` and no entry, and run the quote-fee generation alone, so
/// `quoteFeeFactory` is the one launch factory their records name; `launchpadFactory` there is the
/// collection launchpad, which registers nothing on the hook. Base is built, deployed and verified
/// under the `base` profile (`ops/base/README.md`, The build), so a broadcast there from any other
/// build is refused: its bytes would match neither the rail's verifier nor the explorer's.
///
///   SHARED_HOLDER_HOOK            the hook; default the record's `quoteFeeHook`
///   SHARED_HOLDER_PUBLISHER       the publisher key's address; default `holderRewardsPublisher`
///   SHARED_HOLDER_FINALITY_DELAY  seconds an epoch must be past before it publishes; default
///                                 `holderRewardsFinalityDelay`
///   SHARED_HOLDER_REPLACE=true    required when the record already names a shared factory
///   ALLOW_MAINNET_DEPLOY=true     required to broadcast on a mainnet chain
///   FOUNDRY_PROFILE=base          required to broadcast on a Base network
contract DeploySharedHolderRewards is Script {
    struct Settings {
        address hook;
        address poolManager;
        address publisher;
        uint64 finalityDelay;
        bytes32 initcodeHash;
    }

    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    uint256 internal constant BASE_MAINNET = 8453;
    uint256 internal constant BASE_SEPOLIA = 84532;
    string internal constant DEPLOYMENTS = "./deployments.json";
    string internal constant BASE_MAINNET_RECORD = "./deployments/base-mainnet.json";
    string internal constant BASE_SEPOLIA_RECORD = "./deployments/base-sepolia.json";

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error InvalidPublisher();
    error InvalidFinalityDelay();
    error NoCodeAt(address target);
    error PoolManagerMismatch();
    error FactoryNamesAnotherHook(address factory);
    error AlreadyRecorded(address factory);
    error NotTheBaseProfile(string profile);
    error BuildNotReproducible();

    /// The record a chain's addresses are read from, and the entry inside it. A Base record has no
    /// entry, so every path in it is one segment.
    function recordFor(uint256 chainId)
        public
        pure
        returns (string memory file, string memory entry)
    {
        if (chainId == RH_MAINNET) return (DEPLOYMENTS, "robinhoodMainnet");
        if (chainId == RH_TESTNET) return (DEPLOYMENTS, "robinhoodTestnet");
        if (chainId == BASE_MAINNET) return (BASE_MAINNET_RECORD, "");
        if (chainId == BASE_SEPOLIA) return (BASE_SEPOLIA_RECORD, "");
        revert UnsupportedChain(chainId);
    }

    function isBase(uint256 chainId) public pure returns (bool) {
        return chainId == BASE_MAINNET || chainId == BASE_SEPOLIA;
    }

    function isMainnet(uint256 chainId) public pure returns (bool) {
        return chainId == RH_MAINNET || chainId == BASE_MAINNET;
    }

    function preflight() public view returns (Settings memory c) {
        (string memory file, string memory entry) = recordFor(block.chainid);
        string memory record = vm.readFile(file);
        c = settingsFrom(
            record,
            entry,
            vm.envOr("SHARED_HOLDER_HOOK", address(0)),
            vm.envOr("SHARED_HOLDER_PUBLISHER", address(0)),
            vm.envOr("SHARED_HOLDER_FINALITY_DELAY", uint256(0))
        );
        return _validate(c, record, entry, vm.envOr("SHARED_HOLDER_REPLACE", false));
    }

    /// What the record names, for every setting the environment leaves at zero.
    function settingsFrom(
        string memory record,
        string memory entry,
        address hook,
        address publisher,
        uint256 finalityDelay
    ) public pure returns (Settings memory c) {
        c.hook = hook == address(0) ? _recorded(record, entry, "quoteFeeHook") : hook;
        c.poolManager = _recorded(record, entry, "poolManager");
        c.publisher = publisher == address(0)
            ? _recorded(record, entry, "holderRewardsPublisher")
            : publisher;
        if (finalityDelay == 0) {
            finalityDelay = vm.parseJsonUint(record, _path(entry, "holderRewardsFinalityDelay"));
        }
        if (finalityDelay == 0 || finalityDelay > type(uint64).max) revert InvalidFinalityDelay();
        c.finalityDelay = uint64(finalityDelay);
    }

    /// The checks against the chain and the record, apart from where the settings came from.
    function _validate(Settings memory c, string memory record, string memory entry, bool replace)
        internal
        view
        returns (Settings memory)
    {
        // The automatic publisher signs locally. A contract recipient would require a different worker.
        if (c.publisher == address(0) || c.publisher.code.length != 0) revert InvalidPublisher();
        if (c.hook.code.length == 0) revert NoCodeAt(c.hook);
        if (ISharedHolderHook(c.hook).POOL_MANAGER() != c.poolManager) {
            revert PoolManagerMismatch();
        }
        _requireFactoriesNameHook(record, entry, c.hook);
        string memory recordedKey = _path(entry, "sharedHolderRewardsFactory");
        if (vm.keyExistsJson(record, recordedKey) && !replace) {
            revert AlreadyRecorded(vm.parseJsonAddress(record, recordedKey));
        }
        c.initcodeHash = keccak256(
            abi.encodePacked(
                type(SharedHolderDistributorFactory).creationCode,
                abi.encode(c.hook, c.publisher, c.finalityDelay)
            )
        );
        return c;
    }

    function run() external returns (SharedHolderDistributorFactory factory) {
        Settings memory c = preflight();
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (isMainnet(block.chainid) && broadcasting && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }
        guardBuild(
            block.chainid,
            broadcasting,
            type(SharedHolderDistributorFactory).creationCode,
            vm.envOr("FOUNDRY_PROFILE", string("default"))
        );
        vm.startBroadcast();
        factory =
            new SharedHolderDistributorFactory(ILaunchHook(c.hook), c.publisher, c.finalityDelay);
        vm.stopBroadcast();
        console2.log("chainId", block.chainid);
        console2.log("sharedHolderRewardsFactory", address(factory));
        console2.log("hook", address(factory.HOOK()));
        console2.log("publisher", factory.PUBLISHER());
        console2.log("finalityDelay", factory.FINALITY_DELAY());
        console2.log("factoryInitcodeHash");
        console2.logBytes32(c.initcodeHash);
        console2.log("factoryCodehash");
        console2.logBytes32(address(factory).codehash);
    }

    /// A Base network takes a broadcast from the `base` profile's build and no other, as
    /// `DeployBase.guardBuild` holds the rail itself: a build that carries solc's metadata hash
    /// moves with the checkout's path, and `snapshot` and `bridge` drop the hash too but resolve
    /// imports their own way. Robinhood Chain deploys from the default profile and is not asked.
    function guardBuild(
        uint256 chainId,
        bool broadcasting,
        bytes memory creationCode,
        string memory profile
    ) public pure {
        if (!broadcasting || !isBase(chainId)) return;
        if (keccak256(bytes(profile)) != keccak256("base")) revert NotTheBaseProfile(profile);
        if (!withoutMetadataHash(creationCode)) revert BuildNotReproducible();
    }

    /// Whether a build left solc's metadata hash out of the bytecode: its trailer is then the
    /// compiler version alone, `{"solc": <3 bytes>}` in ten bytes of CBOR and a two-byte length.
    function withoutMetadataHash(bytes memory code) public pure returns (bool) {
        uint256 n = code.length;
        if (n < 12 || code[n - 2] != 0x00 || code[n - 1] != 0x0a) return false;
        return code[n - 12] == 0xa1 && code[n - 11] == 0x64 && code[n - 10] == "s"
            && code[n - 9] == "o" && code[n - 8] == "l" && code[n - 7] == "c" && code[n - 6] == 0x43;
    }

    /// Every launch factory the record names for this chain registers its launches on the hook
    /// the shared factory binds, or those launches could never be served. On Base that is
    /// `quoteFeeFactory` alone.
    function _requireFactoriesNameHook(string memory record, string memory entry, address hook)
        private
        view
    {
        string[4] memory keys =
            ["quoteFeeFactory", "foundersFactory", "etherFactory", "etherFoundersFactory"];
        for (uint256 i; i < keys.length; ++i) {
            string memory key = _path(entry, keys[i]);
            if (!vm.keyExistsJson(record, key)) continue;
            address factory = vm.parseJsonAddress(record, key);
            if (factory.code.length == 0) revert NoCodeAt(factory);
            if (ISharedHolderLaunchFactory(factory).launchHook() != hook) {
                revert FactoryNamesAnotherHook(factory);
            }
        }
    }

    function _recorded(string memory record, string memory entry, string memory field)
        private
        pure
        returns (address)
    {
        return vm.parseJsonAddress(record, _path(entry, field));
    }

    function _path(string memory entry, string memory field) private pure returns (string memory) {
        return bytes(entry).length == 0
            ? string.concat(".", field)
            : string.concat(".", entry, ".", field);
    }
}
