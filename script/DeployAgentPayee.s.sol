// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { AgentPayeeFactory } from "../src/agent/AgentPayeeFactory.sol";

/// Deploys the agent payee factory, whose constructor deploys the one implementation every payee
/// clones. Neither has an owner or binds to a hook, a launch factory or a token: a payee claims
/// from whichever hook its caller names and pays only its NFT's holder, so one deployment serves
/// every launch generation on the chain. The record is read only to refuse a second factory where
/// one is already named, and is written by hand after the addresses are read back, as every
/// record here is (`agentPayeeFactory`, `agentPayeeImplementation`).
///
/// Robinhood Chain's two networks share `deployments.json` under an entry each. Base's have a file
/// each and no entry. Base is built, deployed and verified under the `base` profile
/// (`ops/base/README.md`, The build), so a broadcast there from any other build is refused.
///
///   AGENT_PAYEE_REPLACE=true   required when the record already names a factory
///   ALLOW_MAINNET_DEPLOY=true  required to broadcast on a mainnet chain
///   FOUNDRY_PROFILE=base       required to broadcast on a Base network
contract DeployAgentPayee is Script {
    uint256 internal constant RH_MAINNET = 4663;
    uint256 internal constant RH_TESTNET = 46630;
    uint256 internal constant BASE_MAINNET = 8453;
    uint256 internal constant BASE_SEPOLIA = 84532;
    string internal constant DEPLOYMENTS = "./deployments.json";
    string internal constant BASE_MAINNET_RECORD = "./deployments/base-mainnet.json";
    string internal constant BASE_SEPOLIA_RECORD = "./deployments/base-sepolia.json";

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address factory);
    error NotTheBaseProfile(string profile);
    error BuildNotReproducible();

    function run() external returns (AgentPayeeFactory) {
        return deploy(vm.envOr("AGENT_PAYEE_REPLACE", false));
    }

    /// `run` with the replacement decided by the caller rather than the environment.
    function deploy(bool replace) public returns (AgentPayeeFactory factory) {
        (string memory file, string memory entry) = recordFor(block.chainid);
        if (!replace) refuseRecorded(vm.readFile(file), entry);
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        guardBroadcast(block.chainid, broadcasting, vm.envOr("ALLOW_MAINNET_DEPLOY", false));
        guardBuild(
            block.chainid,
            broadcasting,
            type(AgentPayeeFactory).creationCode,
            vm.envOr("FOUNDRY_PROFILE", string("default"))
        );
        vm.startBroadcast();
        factory = new AgentPayeeFactory();
        vm.stopBroadcast();
        address implementation = factory.IMPLEMENTATION();
        console2.log("chainId", block.chainid);
        console2.log("agentPayeeFactory", address(factory));
        console2.log("agentPayeeImplementation", implementation);
        console2.log("factoryInitcodeHash");
        console2.logBytes32(keccak256(type(AgentPayeeFactory).creationCode));
        console2.log("factoryCodehash");
        console2.logBytes32(address(factory).codehash);
        console2.log("implementationCodehash");
        console2.logBytes32(implementation.codehash);
    }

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

    /// Payees are addressed by their factory, so a second factory names a different payee for
    /// every NFT, and a launch wired to a payee the record no longer leads to would show no agent.
    /// A network keeps the factory its record names unless a replacement is asked for.
    function refuseRecorded(string memory record, string memory entry) public view {
        string memory key = bytes(entry).length == 0
            ? ".agentPayeeFactory"
            : string.concat(".", entry, ".agentPayeeFactory");
        if (!vm.keyExistsJson(record, key)) return;
        try vm.parseJsonAddress(record, key) returns (address recorded) {
            if (recorded != address(0)) revert AlreadyRecorded(recorded);
        } catch { }
    }

    function guardBroadcast(uint256 chainId, bool broadcasting, bool allowMainnet) public pure {
        if (isMainnet(chainId) && broadcasting && !allowMainnet) revert MainnetNotAuthorized();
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
}
