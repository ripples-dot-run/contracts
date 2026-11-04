// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { CollectionParams, Mode } from "../Collection721.sol";
import { LinkedParams } from "../TokenLaunchFactory.sol";
import { IFeeLiquidityLinkedDualFill } from "../interfaces/IFeeLiquidityLinkedDualFill.sol";
import {
    IFeeLiquidityLinkedDualFillFactory
} from "../interfaces/IFeeLiquidityLinkedDualFillFactory.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";
import {
    FeeLiquidityLinkedDualFillDeployer
} from "../libraries/FeeLiquidityLinkedDualFillDeployer.sol";
import { FeeLaunchParams, FeeLiquidityLaunchFactory } from "./FeeLiquidityLaunchFactory.sol";

/// @title FeeLiquidityLinkedDualFillFactory
/// @notice Mirrors `EtherLinkedDualFillFactory` for `FeeLiquidityLaunchFactory`, with
///         `FeeLaunchParams` in place of `LaunchParams` and the launch's `creatorFeeBps` held to
///         that factory's ceiling.
///
///         Deploys the Robinhood Chain side of every combined Dual Fill on the ether generation,
///         and is the record of which of those fills are real.
///
/// `LinkedDualFillFactory` with the asset taken out: a fill here escrows the chain's own ETH, its
/// market settles in it and its collection is priced in it, so there is no fee token to approve
/// and the bond is the create call's value. Everything the launch will be is fixed here, before
/// any money arrives, and held to what the launch factory and the collection will accept when the
/// fill opens: the supplies, the native row's linked shape, the identity, the coupling and the
/// collection's terms.
///
/// The collection is held to one shape: pre-generated artwork at a base URI that `open` freezes,
/// minting from the open with no end time, no later waves and the vest kept by the wallet that
/// minted. Its price has to route at least the minters' share at the opening price once every
/// piece has sold, so a sold-out collection never hands minters tokens below what contributors
/// paid.
///
/// No owner, no fee and no setter. Both sides of a combined Dual Fill open or neither, so a fill
/// here can never be created to open alone.
contract FeeLiquidityLinkedDualFillFactory is IFeeLiquidityLinkedDualFillFactory, ReentrancyGuard {
    uint256 public constant MAX_FILL_BPS = 4_000;
    uint64 public constant MIN_DURATION = 10 minutes;
    uint64 public constant MAX_DURATION = 24 hours;
    uint64 public constant MIN_PUBLIC_WINDOW = 10 minutes;
    uint64 public constant OPEN_GRACE = 15 minutes;
    /// The total a form-made combined launch on the ether factory mints at the default 5% minters'
    /// share: curve 800M and pool 265M with the share on top. Held here for every share, so a
    /// combined side opens at the same price, 1.68 ETH of market cap, as every other market.
    uint256 public constant TOTAL_SUPPLY = 1_121_052_631_578_947_368_421_052_631;
    uint256 public constant LP_SUPPLY = 265_000_000e18;
    uint256 public constant V_TOKEN_INIT = 1_073_000_000e18;
    uint96 public constant MAX_CREATOR_TAX_BPS = 1_000;
    /// `FeeLiquidityLaunchFactory.MAX_CREATOR_FEE_BPS`: the most of the trade fee a launch may give
    /// its creator.
    uint96 public constant MAX_CREATOR_FEE_BPS = 7_000;
    uint256 public constant MAX_NAME_BYTES = 32;
    uint256 public constant MAX_SYMBOL_BYTES = 10;
    uint96 public constant MAX_NFT_ALLOCATION_BPS = 500;
    uint96 public constant MAX_ROYALTY_BPS = 1_000;
    /// `open` stores the identity in the token and the collection at about 700 gas a byte, on top
    /// of an open that costs about 13M with a short one, so a combined side is held tighter than
    /// the launch factory's own limits; see `LinkedDualFillFactory`.
    uint256 public constant MAX_URI_BYTES = 200;
    uint256 public constant MAX_PIECES = 1_000;
    uint256 internal constant MAX_DESCRIPTION_BYTES = 768;
    uint256 internal constant MAX_SOCIAL_BYTES = 96;
    uint256 internal constant MAX_WALLET_CAP = 65_535;
    uint64 internal constant MAX_VEST_CLIFF = 365 days;
    uint64 internal constant MAX_VEST_DURATION = 1_460 days;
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

    /// @notice The curve a combined launch declares for a minters' share of `nftAllocationBps`,
    ///         so that curve, pool position and share add up to exactly `TOTAL_SUPPLY`.
    function curveSupplyFor(uint96 nftAllocationBps) public pure returns (uint256) {
        return (TOTAL_SUPPLY * (BPS - nftAllocationBps)) / BPS - LP_SUPPLY;
    }

    /// @notice Deploy a fill for the caller's side of the combined Dual Fill `dualFillKey`,
    ///         funded with its launch bond, which is this call's value.
    function createFill(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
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
        if (openAlone) revert OpenAloneRefused();
        _checkCoupling(lp);
        IQuoteRegistry.QuoteEconomics memory e = _checkLaunch(tp, lp);
        _checkCollection(tp, np, lp, e.minPriceQuote);
        if (target == 0 || target > (tp.graduationQuote * MAX_FILL_BPS) / BPS) {
            revert InvalidTarget();
        }
        if (feeBudget < FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).launchFee()) {
            revert FeeBudgetTooLow();
        }
        if (msg.value != feeBudget) revert WrongPayment();

        IFeeLiquidityLinkedDualFill.Init memory init = IFeeLiquidityLinkedDualFill.Init({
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
            openAlone: false,
            feeBudget: feeBudget,
            paramsHash: keccak256(abi.encode(tp, np, lp))
        });
        fill = FeeLiquidityLinkedDualFillDeployer.deploy(init);
        if (fill.balance != feeBudget) revert WrongPayment();

        fillOf[msg.sender][dualFillKey] = fill;
        isFill[fill] = true;
        _fills.push(fill);
        _announce(fill, init, tp, np, lp);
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

    /// The minters' share is held to 5% so the curve keeps most of the supply, and the vest is
    /// the minting wallet's on a collection that can never grow a second wave.
    function _checkCoupling(LinkedParams calldata lp) private pure {
        if (
            lp.nftAllocationBps == 0 || lp.nftAllocationBps > MAX_NFT_ALLOCATION_BPS
                || lp.mintToCurveBps == 0 || lp.mintToCurveBps > BPS
                || lp.vestCliff > MAX_VEST_CLIFF || lp.vestDuration > MAX_VEST_DURATION
                || lp.objectClaim || lp.wavesOpen
        ) revert InvalidCoupling();
    }

    /// The launch `open` will create, held to the native row's linked shape and to the one
    /// identity both chains can carry. The curve is whatever leaves exactly `TOTAL_SUPPLY` once
    /// the launch factory has reserved the minters' share on top of curve and pool.
    function _checkLaunch(FeeLaunchParams calldata tp, LinkedParams calldata lp)
        private
        view
        returns (IQuoteRegistry.QuoteEconomics memory e)
    {
        if (
            tp.curveSupply != curveSupplyFor(lp.nftAllocationBps) || tp.lpTokenSupply != LP_SUPPLY
                || tp.vTokenInit != V_TOKEN_INIT
        ) revert SupplyMismatch();
        if (tp.quote != QUOTE) revert QuoteMismatch();

        address registry = FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).quoteRegistry();
        if (registry == address(0) || !IQuoteRegistry(registry).approvedQuote(QUOTE)) {
            revert EconomicsMismatch();
        }
        e = IQuoteRegistry(registry).quoteEconomics(QUOTE);
        if (e.decimals != 18) revert QuoteDecimalsMismatch();
        if (tp.vQuoteInit != e.phantomQuote || tp.graduationQuote != e.graduationThreshold) {
            revert EconomicsMismatch();
        }

        if (tp.creatorFeeBps > MAX_CREATOR_FEE_BPS) revert InvalidParams();
        if (
            tp.lpUnlockAt != 0 || tp.creatorTaxBps > MAX_CREATOR_TAX_BPS
                || !_within(tp.name, 1, MAX_NAME_BYTES) || !_within(tp.symbol, 1, MAX_SYMBOL_BYTES)
                || !_within(tp.logo, 1, MAX_URI_BYTES)
                || !_within(tp.description, 0, MAX_DESCRIPTION_BYTES)
                || !_within(tp.twitter, 0, MAX_SOCIAL_BYTES)
                || !_within(tp.telegram, 0, MAX_SOCIAL_BYTES)
                || !_within(tp.discord, 0, MAX_SOCIAL_BYTES)
                || !_within(tp.website, 0, MAX_SOCIAL_BYTES)
                || !_within(tp.farcaster, 0, MAX_SOCIAL_BYTES)
        ) revert InvalidParams();
    }

    /// The collection carries the launch's own name and symbol, is priced in ETH like its
    /// market, and is the one shape `open` can freeze: pre-generated pieces at a base URI with no
    /// placeholder. The last check is the one that sizes it: every piece sold routes at least the
    /// minters' share priced at the opening reserves.
    function _checkCollection(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint256 minPriceQuote
    ) private pure {
        if (
            np.quote != QUOTE || keccak256(bytes(np.name)) != keccak256(bytes(tp.name))
                || keccak256(bytes(np.symbol)) != keccak256(bytes(tp.symbol)) || np.maxSupply == 0
                || np.maxSupply > MAX_PIECES || np.perWalletCap > MAX_WALLET_CAP
                || np.startTime != 0 || np.endTime != 0 || np.mode != Mode.PREGEN
                || !_within(np.baseURI, 1, MAX_URI_BYTES) || bytes(np.placeholderURI).length != 0
                || np.royaltyBps > MAX_ROYALTY_BPS || np.priceQuote < minPriceQuote
                || Math.mulDiv(np.priceQuote, lp.mintToCurveBps, BPS) == 0
        ) revert InvalidCollection();

        uint256 mintersShare = (TOTAL_SUPPLY * lp.nftAllocationBps) / BPS;
        if (
            Math.mulDiv(np.priceQuote, np.maxSupply * lp.mintToCurveBps, BPS)
                < Math.mulDiv(mintersShare, tp.vQuoteInit, tp.vTokenInit)
        ) revert InvalidCollection();
    }

    function _announce(
        address fill,
        IFeeLiquidityLinkedDualFill.Init memory init,
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp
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
            tp,
            np,
            lp
        );
    }

    function _within(string calldata value, uint256 min, uint256 max) private pure returns (bool) {
        uint256 length = bytes(value).length;
        return length >= min && length <= max;
    }
}
