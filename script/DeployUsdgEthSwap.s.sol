// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IUniswapV3PoolLike, IWETH9Like } from "../src/credit/IUniswapV3PoolLike.sol";
import { UsdgEthSwap } from "../src/credit/UsdgEthSwap.sol";

interface IPricedCreditor {
    function SWAP_POOL() external view returns (address);
}

/// Deploys the USDG-to-ETH swap a launch paid from a Priors line signs, on Robinhood Chain, against
/// the same pinned pool the recorded Priors creditor prices from. Recorded by hand as `usdgEthSwap`.
///
///   USDG_ETH_SWAP_REPLACE=true  required when the record already names a swap
///   ALLOW_MAINNET_DEPLOY=true   required to broadcast
contract DeployUsdgEthSwap is Script {
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant SWAP_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;

    string internal constant DEPLOYMENTS = "./deployments.json";

    error UnsupportedChain(uint256 chainId);
    error MainnetNotAuthorized();
    error AlreadyRecorded(address swap);
    error ChainDisagrees(string what);

    function run() external returns (UsdgEthSwap swap) {
        if (block.chainid != 4663) revert UnsupportedChain(block.chainid);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && !vm.envOr("ALLOW_MAINNET_DEPLOY", false)) {
            revert MainnetNotAuthorized();
        }
        string memory record = vm.readFile(DEPLOYMENTS);
        if (!vm.envOr("USDG_ETH_SWAP_REPLACE", false) && vm.keyExistsJson(record, ".robinhoodMainnet.usdgEthSwap")) {
            revert AlreadyRecorded(vm.parseJsonAddress(record, ".robinhoodMainnet.usdgEthSwap"));
        }
        // The swap and the creditor trade in one pool, so a creditor on another pool is a record to fix first.
        if (vm.keyExistsJson(record, ".robinhoodMainnet.priorsCreditor")) {
            address creditor = vm.parseJsonAddress(record, ".robinhoodMainnet.priorsCreditor");
            if (IPricedCreditor(creditor).SWAP_POOL() != SWAP_POOL) revert ChainDisagrees("creditor pool");
        }
        if (IUniswapV3PoolLike(SWAP_POOL).fee() != 100) revert ChainDisagrees("swap fee");
        vm.startBroadcast();
        swap = new UsdgEthSwap(IERC20(USDG), IWETH9Like(WETH), IUniswapV3PoolLike(SWAP_POOL));
        vm.stopBroadcast();
        console2.log("usdgEthSwap", address(swap));
        console2.logBytes32(address(swap).codehash);
    }
}
