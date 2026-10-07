// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";

/// @notice The quote list of the ether generation. `QuoteRegistry` with one difference: the
///         chain's own coin is a quote here, keyed by `address(0)`, and it is the default.
///
///         `QuoteRegistry` reads `address(0)` as "use the default" and refuses to approve it, and
///         its default is WETH. On this generation a launch that names no quote settles in ETH
///         itself, so the zero address is a real row with real economics, approved and restated
///         like any other, and the one row that cannot be revoked. Every ERC-20 quote (the
///         stocks, $RIPPLES, PENGU) is admitted exactly as before.
///
///         Everything else `QuoteRegistry`'s own doc says still holds: read at create only, an
///         asset list and not a permission list, append-only enumeration.
contract EtherQuoteRegistry is IQuoteRegistry, Ownable2Step {
    /// The asset a launch settles in when it names `address(0)`: the chain's own coin, which is
    /// `address(0)` to Uniswap v4 as well. Kept as a function of the interface rather than a
    /// field so a reader asking either generation's registry gets one shape of answer.
    address public constant NATIVE = address(0);

    mapping(address quote => bool) public approvedQuote;
    mapping(address quote => QuoteEconomics) private _economics;

    address[] private _quoteList;
    mapping(address quote => bool) private _listed;

    error NotAContract();

    constructor(address owner_) Ownable(owner_) { }

    /// @inheritdoc IQuoteRegistry
    function defaultQuote() external pure returns (address) {
        return NATIVE;
    }

    /// @inheritdoc IQuoteRegistry
    /// @dev The launch fee on this generation is the chain's own coin, sent as the create
    ///      transaction's value. There is no fee token to approve, which `address(0)` says.
    function feeToken() external pure returns (address) {
        return NATIVE;
    }

    /// @notice Put an asset on the list, or restate the economics of one already on it. The
    ///         native row is `address(0)` with 18 decimals; an ERC-20 row is held to the asset's
    ///         own `decimals()` as `QuoteRegistry.approveQuote` holds it.
    function approveQuote(address quote, QuoteEconomics calldata e) external onlyOwner {
        if (quote != NATIVE && quote.code.length == 0) revert NotAContract();
        if (e.phantomQuote == 0 || e.graduationThreshold == 0 || e.standalonePhantomQuote == 0) {
            revert QuoteEconomicsMismatch();
        }
        if (e.standalonePhantomQuote > e.phantomQuote) revert QuoteEconomicsMismatch();
        // The target pairs its own raise: `t * (t + p) >= p * p`, see `QuoteRegistry` for the
        // derivation. A row at Pons's multiple (t = 2.5 p) clears it by a wide margin.
        if (
            uint256(e.graduationThreshold) * (e.graduationThreshold + e.phantomQuote)
                < uint256(e.phantomQuote) * e.phantomQuote
        ) revert QuoteEconomicsMismatch();
        if (e.decimals != _decimalsOf(quote)) revert QuoteDecimalsMismatch();

        _economics[quote] = e;
        approvedQuote[quote] = true;
        if (!_listed[quote]) {
            _listed[quote] = true;
            _quoteList.push(quote);
        }
        emit QuoteApproved(
            quote,
            e.phantomQuote,
            e.graduationThreshold,
            e.decimals,
            e.minPriceQuote,
            e.standalonePhantomQuote
        );
    }

    /// @notice Refused, for the reason `QuoteRegistry.renounceOwnership` gives.
    function renounceOwnership() public pure override {
        revert();
    }

    /// @notice Take an asset off the list. The native row cannot be revoked: it is the default,
    ///         and a factory reads an unapproved default as a deployment with no row at all.
    function revokeQuote(address quote) external onlyOwner {
        if (!approvedQuote[quote]) revert QuoteNotApproved();
        if (quote == NATIVE) revert QuoteNotApproved();
        approvedQuote[quote] = false;
        emit QuoteRevoked(quote);
    }

    function quoteEconomics(address quote) external view returns (QuoteEconomics memory) {
        return _economics[quote];
    }

    function quoteCount() external view returns (uint256) {
        return _quoteList.length;
    }

    function quotes(uint256 offset, uint256 limit) external view returns (address[] memory page) {
        uint256 total = _quoteList.length;
        if (offset >= total) return new address[](0);
        uint256 end = limit > total - offset ? total : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = _quoteList[i];
        }
    }

    function _decimalsOf(address quote) private view returns (uint8) {
        if (quote == NATIVE) return 18;
        try IERC20Metadata(quote).decimals() returns (uint8 d) {
            return d;
        } catch {
            revert QuoteDecimalsMismatch();
        }
    }
}
