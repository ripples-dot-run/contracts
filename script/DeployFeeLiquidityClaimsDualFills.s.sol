// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { console2 } from "forge-std/Script.sol";
import { FeeLiquidityDualFillFactory } from "../src/ether/FeeLiquidityDualFillFactory.sol";
import {
    FeeLiquidityLinkedDualFillFactory
} from "../src/ether/FeeLiquidityLinkedDualFillFactory.sol";
import {
    DeployFeeLiquidityDualFills,
    IFeeLiquidityFillLaunchFactoryReads
} from "./DeployFeeLiquidityDualFills.s.sol";

interface IFillHookAdmission {
    function allowedLaunchpad(address launchpad) external view returns (bool);
}

interface IFillFactoryReads {
    function LAUNCH_FACTORY() external view returns (address);
    function KEEPER() external view returns (address);
    function QUOTE() external view returns (address);
    function NATIVE_WRAP() external view returns (bool);
    function MAX_CREATOR_FEE_BPS() external view returns (uint96);
    function fillCount() external view returns (uint256);
}

/// The comparison a claims pair is held to: its runtime code against the live pair's, with the
/// two immutables every fill factory carries (`LAUNCH_FACTORY`, `KEEPER`) set to the live pair's
/// values and the compiler's metadata trailer left out, since that hashes the checkout the build
/// ran in. Equal code is the same source, compiler settings and deployer libraries, so the fills
/// the new pair creates are byte for byte the ones the live pair creates.
abstract contract LivePairCode {
    function sameCodeAsLive(
        address deployed,
        address live,
        address launchFactory,
        address liveLaunchFactory,
        address keeper,
        address liveKeeper
    ) public view returns (bool) {
        bytes memory code = deployed.code;
        bytes memory liveCode = live.code;
        if (code.length == 0 || code.length != liveCode.length) return false;
        _swap(code, launchFactory, liveLaunchFactory);
        _swap(code, keeper, liveKeeper);
        return _withoutMetadata(code) == _withoutMetadata(liveCode);
    }

    /// Every 32-byte word of `code` that holds `from` as an immutable is rewritten to `to`.
    function _swap(bytes memory code, address from, address to) internal pure {
        bytes32 a = bytes32(uint256(uint160(from)));
        bytes32 b = bytes32(uint256(uint160(to)));
        if (a == b) return;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != a) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), b)
            }
            i += 31;
        }
    }

    /// The hash of `code` without the CBOR trailer, whose length is its last two bytes.
    function _withoutMetadata(bytes memory code) private pure returns (bytes32 hash) {
        uint256 n = code.length;
        uint256 trailer = (uint256(uint8(code[n - 2])) << 8 | uint256(uint8(code[n - 1]))) + 2;
        if (trailer > n) return keccak256(code);
        assembly ("memory-safe") {
            hash := keccak256(add(code, 32), sub(n, trailer))
        }
    }
}

/// `DeployFeeLiquidityDualFills` bound to `feeLiquidityClaimsFactory`: the same two contracts with
/// no source change, so a Crosscurrent's Robinhood market opens on the factory whose locker keeps
/// the reserve as PoolManager claims. Two transactions and nothing else. The factories have no
/// owner, no setter and nothing that admits them, so there is no Safe step; the claims factory
/// takes a launch from any caller once the hook admits it, which the preflight checks.
///
/// On 4663 the run refuses unless both factories come out as the live pair's code, which holds
/// the build to `FOUNDRY_PROFILE=standard_lp` and to the live pair's deployer libraries:
///
///   --libraries src/libraries/FeeLiquidityDualFillDeployer.sol:FeeLiquidityDualFillDeployer:0x01f34c0edbD90394c090f8FE0A25ccc4601B8a8f
///   --libraries src/libraries/FeeLiquidityLinkedDualFillDeployer.sol:FeeLiquidityLinkedDualFillDeployer:0xb12f4A228387920801F51415e1DcF37380389015
///
/// and the keeper has to be the record's `dualFillKeeper`, the key the running openers hold.
contract DeployFeeLiquidityClaimsDualFills is DeployFeeLiquidityDualFills, LivePairCode {
    error NotAdmitted(address launchFactory);
    error KeeperNotTheOpener(address keeper, address opener);
    error NotTheLivePairCode(address deployed);

    function preflight() public view virtual override returns (Settings memory c) {
        c = super.preflight();
        if (!IFillHookAdmission(c.hook).allowedLaunchpad(c.launchFactory)) {
            revert NotAdmitted(c.launchFactory);
        }
        if (block.chainid != RH_MAINNET) return c;
        address opener =
            _recorded(vm.readFile(DEPLOYMENTS), entryFor(block.chainid), "dualFillKeeper");
        if (c.keeper != opener) revert KeeperNotTheOpener(c.keeper, opener);
    }

    function run()
        public
        virtual
        override
        returns (FeeLiquidityDualFillFactory fills, FeeLiquidityLinkedDualFillFactory linkedFills)
    {
        (fills, linkedFills) = super.run();
        if (block.chainid != RH_MAINNET) return (fills, linkedFills);
        string memory record = vm.readFile(DEPLOYMENTS);
        string memory entry = entryFor(block.chainid);
        address liveLaunchFactory = _recorded(record, entry, "feeLiquidityFactory");
        address keeper = _recorded(record, entry, "dualFillKeeper");
        address launchFactory = fills.LAUNCH_FACTORY();
        if (!sameCodeAsLive(
                address(fills),
                _recorded(record, entry, "feeLiquidityDualFillFactory"),
                launchFactory,
                liveLaunchFactory,
                keeper,
                keeper
            )) revert NotTheLivePairCode(address(fills));
        if (!sameCodeAsLive(
                address(linkedFills),
                _recorded(record, entry, "feeLiquidityLinkedDualFillFactory"),
                launchFactory,
                liveLaunchFactory,
                keeper,
                keeper
            )) revert NotTheLivePairCode(address(linkedFills));
        console2.log("both factories are the live pair's code, bound to the claims factory");
    }

    function _launchFactoryKey() internal pure override returns (string memory) {
        return "feeLiquidityClaimsFactory";
    }
}

/// Reads a deployed claims pair back against the record and the live pair, and sends nothing:
///
///   forge script script/DeployFeeLiquidityClaimsDualFills.s.sol:ReadBackFeeLiquidityClaimsDualFills \
///     --sig 'run(address,address)' <fills> <linkedFills> --rpc-url "$RH_MAINNET_RPC_URL"
///
/// Prints `READ-BACK OK`, or reverts with the first field that differs.
contract ReadBackFeeLiquidityClaimsDualFills is DeployFeeLiquidityClaimsDualFills {
    error ReadBackFailed(string field);

    function run(address fills, address linkedFills) external view {
        Settings memory c = preflight();
        string memory record = vm.readFile(DEPLOYMENTS);
        string memory entry = entryFor(block.chainid);
        _check(fills, c, "fills");
        _check(linkedFills, c, "linkedFills");
        if (block.chainid == RH_MAINNET) {
            address liveLaunchFactory = _recorded(record, entry, "feeLiquidityFactory");
            if (!sameCodeAsLive(
                    fills,
                    _recorded(record, entry, "feeLiquidityDualFillFactory"),
                    c.launchFactory,
                    liveLaunchFactory,
                    c.keeper,
                    c.keeper
                )) revert ReadBackFailed("fills code");
            if (!sameCodeAsLive(
                    linkedFills,
                    _recorded(record, entry, "feeLiquidityLinkedDualFillFactory"),
                    c.launchFactory,
                    liveLaunchFactory,
                    c.keeper,
                    c.keeper
                )) revert ReadBackFailed("linkedFills code");
        }
        console2.log("launchFactory", c.launchFactory);
        console2.log("keeper", c.keeper);
        console2.log("fills", fills, IFillFactoryReads(fills).fillCount());
        console2.log("linkedFills", linkedFills, IFillFactoryReads(linkedFills).fillCount());
        console2.log("READ-BACK OK");
    }

    function _check(address factory, Settings memory c, string memory name) private view {
        if (factory.code.length == 0) revert ReadBackFailed(string.concat(name, " code"));
        IFillFactoryReads f = IFillFactoryReads(factory);
        if (f.LAUNCH_FACTORY() != c.launchFactory) {
            revert ReadBackFailed(string.concat(name, " LAUNCH_FACTORY"));
        }
        if (f.KEEPER() != c.keeper) revert ReadBackFailed(string.concat(name, " KEEPER"));
        if (f.QUOTE() != address(0)) revert ReadBackFailed(string.concat(name, " QUOTE"));
        if (!f.NATIVE_WRAP()) revert ReadBackFailed(string.concat(name, " NATIVE_WRAP"));
        uint96 ceiling = IFeeLiquidityFillLaunchFactoryReads(c.launchFactory).MAX_CREATOR_FEE_BPS();
        if (f.MAX_CREATOR_FEE_BPS() != ceiling) {
            revert ReadBackFailed(string.concat(name, " MAX_CREATOR_FEE_BPS"));
        }
    }
}
