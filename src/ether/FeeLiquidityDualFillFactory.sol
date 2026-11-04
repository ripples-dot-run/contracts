// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IFeeLiquidityDualFill } from "../interfaces/IFeeLiquidityDualFill.sol";
import { IFeeLiquidityDualFillFactory } from "../interfaces/IFeeLiquidityDualFillFactory.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";
import { FeeLiquidityDualFillDeployer } from "../libraries/FeeLiquidityDualFillDeployer.sol";
import { FeeLaunchParams, FeeLiquidityLaunchFactory } from "./FeeLiquidityLaunchFactory.sol";

/// @title FeeLiquidityDualFillFactory
/// @notice Mirrors `EtherDualFillFactory` for `FeeLiquidityLaunchFactory`, with `FeeLaunchParams`
///         in place of `LaunchParams` and the launch's `creatorFeeBps` held to that factory's
///         ceiling.
///
///         Deploys the Robinhood Chain side of every fill-first Dual Fill on the ether
///         generation, and is the record of which fills are real.
///
/// `DualFillFactory` with the asset taken out: a fill here escrows the chain's own ETH, which is
/// what the ether launch factory settles in by default and takes its fee in, so there is no fee
/// token to approve and the bond is the create call's value. A fill's launch parameters are held
/// to the registry's native row and committed to by hash before any money arrives, so a side
/// that takes deposits is one whose launch the factory will accept. `isFill` and
/// `fillOf(creator, dualFillKey)` answer the rest in one read each.
///
/// The token-only pool supply is the ether row's: the row opens every market at the same price
/// and the factory's seed rule sizes the pool from the standalone reserve.
///
/// No owner, no fee and no setter. Rotating the keeper is a new factory, and fills already
/// created on this one run out under the keeper they were created with.
contract FeeLiquidityDualFillFactory is IFeeLiquidityDualFillFactory, ReentrancyGuard {
    uint256 public constant MAX_FILL_BPS = 4_000;
    uint64 public constant MIN_DURATION = 10 minutes;
    uint64 public constant MAX_DURATION = 24 hours;
    uint64 public constant MIN_PUBLIC_WINDOW = 10 minutes;
    uint64 public constant OPEN_GRACE = 15 minutes;
    uint256 public constant CURVE_SUPPLY = 800_000_000e18;
    uint256 public constant LP_SUPPLY = 321_052_631_578_947_368_421_052_631;
    uint256 public constant V_TOKEN_INIT = 1_073_000_000e18;
    uint96 public constant MAX_CREATOR_TAX_BPS = 1_000;
    /// `FeeLiquidityLaunchFactory.MAX_CREATOR_FEE_BPS`: the most of the trade fee a launch may give
    /// its creator.
    uint96 public constant MAX_CREATOR_FEE_BPS = 7_000;
    uint256 public constant MAX_NAME_BYTES = 32;
    uint256 public constant MAX_SYMBOL_BYTES = 10;
    uint256 internal constant MAX_LOGO_BYTES = 512;
    uint256 internal constant MAX_DESCRIPTION_BYTES = 2_048;
    uint256 internal constant MAX_SOCIAL_BYTES = 256;
    uint256 internal constant BPS = 10_000;
    /// The chain's own coin, in both roles the first generation's factory keeps apart.
    address public constant QUOTE = address(0);
    address public constant FEE_TOKEN = address(0);
    /// Every fill here takes native deposits, which is all it takes.
    bool public constant NATIVE_WRAP = true;

    address public immutable LAUNCH_FACTORY;
    address public immutable KEEPER;

    mapping(address creator => mapping(bytes32 dualFillKey => address fill)) public fillOf;
    mapping(address fill => bool) public isFill;
    address[] private _fills;

    constructor(address launchFactory, address keeper) {
        if (launchFactory == address(0) || keeper == address(0)) revert ZeroAddress();
        if (launchFactory.code.length == 0) revert NotAContract();
        if (FeeLiquidityLaunchFactory(payable(launchFactory)).QUOTE() != address(0)) {
            revert QuoteMismatch();
        }
        LAUNCH_FACTORY = launchFactory;
        KEEPER = keeper;
    }

    /// @notice Deploy a fill for the caller's side of the Dual Fill `dualFillKey`, funded with its
    ///         launch bond, which is this call's value. The fill escrows ETH, and its launch has
    ///         to name it.
    /// @dev The launch is held here to the supplies, the native row and the identity limits the
    ///      launch factory will accept, so a fill that takes deposits can open. The launch
    ///      factory's owner can still raise the fee past the bond or restate the row; each makes
    ///      `open` revert, and the side refunds after its grace like any side that did not open.
    function createFill(
        FeeLaunchParams calldata p,
        bytes32 dualFillKey,
        uint256 target,
        uint64 deadline,
        uint64 publicUntil,
        bool openAlone,
        uint256 feeBudget
    ) external payable nonReentrant returns (address fill) {
        if (dualFillKey == bytes32(0)) revert InvalidDualFillKey();
        if (fillOf[msg.sender][dualFillKey] != address(0)) revert FillExists();
        _checkWindows(deadline, publicUntil);
        _checkParams(p);
        if (target == 0 || target > (p.graduationQuote * MAX_FILL_BPS) / BPS) {
            revert InvalidTarget();
        }
        if (feeBudget < FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).launchFee()) {
            revert FeeBudgetTooLow();
        }
        if (msg.value != feeBudget) revert WrongPayment();

        IFeeLiquidityDualFill.Init memory init = IFeeLiquidityDualFill.Init({
            launchFactory: LAUNCH_FACTORY,
            quote: QUOTE,
            feeToken: FEE_TOKEN,
            keeper: KEEPER,
            nativeWrap: NATIVE_WRAP,
            creator: msg.sender,
            dualFillKey: dualFillKey,
            target: target,
            deadline: deadline,
            publicUntil: publicUntil,
            openAlone: openAlone,
            feeBudget: feeBudget,
            paramsHash: keccak256(abi.encode(p))
        });
        fill = FeeLiquidityDualFillDeployer.deploy(init);
        if (fill.balance != feeBudget) revert WrongPayment();

        fillOf[msg.sender][dualFillKey] = fill;
        isFill[fill] = true;
        _fills.push(fill);
        _announce(fill, init, p);
    }

    function fillCount() external view returns (uint256) {
        return _fills.length;
    }

    function fills(uint256 offset, uint256 limit) external view returns (address[] memory page) {
        uint256 total = _fills.length;
        if (offset >= total) return new address[](0);
        uint256 end = limit > total - offset ? total : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = _fills[i];
        }
    }

    /// Every fill here settles in ETH; the answer is the zero address either way, as the
    /// interface spells "the chain's own coin".
    function quoteOf(address fill) external view returns (address) {
        return isFill[fill] ? QUOTE : address(0);
    }

    function _checkWindows(uint64 deadline, uint64 publicUntil) private view {
        uint256 nowTs = block.timestamp;
        if (
            deadline < nowTs + MIN_DURATION || deadline > nowTs + MAX_DURATION
                || publicUntil < nowTs + MIN_PUBLIC_WINDOW || publicUntil > deadline
        ) revert InvalidDeadline();
    }

    /// The launch `open` will create, held to what the launch factory would accept from it and
    /// to the one identity both chains can carry. The quote has to be the chain's own coin, which
    /// the ether registry prices as its native row; the reserves are that row's standalone shape.
    function _checkParams(FeeLaunchParams calldata p) private view {
        if (
            p.curveSupply != CURVE_SUPPLY || p.lpTokenSupply != LP_SUPPLY
                || p.vTokenInit != V_TOKEN_INIT
        ) revert SupplyMismatch();
        if (p.quote != QUOTE) revert QuoteMismatch();

        address registry = FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).quoteRegistry();
        if (registry == address(0) || !IQuoteRegistry(registry).approvedQuote(QUOTE)) {
            revert EconomicsMismatch();
        }
        IQuoteRegistry.QuoteEconomics memory e = IQuoteRegistry(registry).quoteEconomics(QUOTE);
        if (e.decimals != 18) revert QuoteDecimalsMismatch();
        if (p.vQuoteInit != e.standalonePhantomQuote || p.graduationQuote != e.graduationThreshold)
        {
            revert EconomicsMismatch();
        }

        if (p.creatorFeeBps > MAX_CREATOR_FEE_BPS) revert InvalidParams();
        if (
            p.lpUnlockAt != 0 || p.creatorTaxBps > MAX_CREATOR_TAX_BPS
                || !_within(p.name, 1, MAX_NAME_BYTES) || !_within(p.symbol, 1, MAX_SYMBOL_BYTES)
                || !_within(p.logo, 1, MAX_LOGO_BYTES)
                || !_within(p.description, 0, MAX_DESCRIPTION_BYTES)
                || !_within(p.twitter, 0, MAX_SOCIAL_BYTES)
                || !_within(p.telegram, 0, MAX_SOCIAL_BYTES)
                || !_within(p.discord, 0, MAX_SOCIAL_BYTES)
                || !_within(p.website, 0, MAX_SOCIAL_BYTES)
                || !_within(p.farcaster, 0, MAX_SOCIAL_BYTES)
        ) revert InvalidParams();
    }

    function _announce(
        address fill,
        IFeeLiquidityDualFill.Init memory init,
        FeeLaunchParams calldata p
    ) private {
        emit FillCreated(
            fill,
            init.creator,
            init.dualFillKey,
            init.target,
            init.deadline,
            init.publicUntil,
            init.openAlone,
            init.feeBudget,
            init.paramsHash,
            p
        );
    }

    function _within(string calldata value, uint256 min, uint256 max) private pure returns (bool) {
        uint256 length = bytes(value).length;
        return length >= min && length <= max;
    }
}
