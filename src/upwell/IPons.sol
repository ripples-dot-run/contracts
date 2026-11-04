// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// @notice The parts of Pons v2 an Upwell buys through, from Pons's verified source on Robinhood
///         Chain (factory `0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e`, read 2026-10-24).
interface IPonsFactory {
    struct LaunchedToken {
        address token;
        address curve;
        address deployer;
        address creatorFeeRecipient;
        /// `address(0)` for a launch priced in ETH, otherwise the ERC-20 it is priced in.
        address pairToken;
        uint256 graduationThreshold;
        uint24 poolFee;
        int24 tickSpacing;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        /// 0 on the curve, 1 swept (curve closed, pool not opened yet), 2 trading in the pool,
        /// 3 rescued.
        uint8 phase;
        uint256 sweptQuote;
        uint256 sweptTokens;
        uint256 sweptAt;
        bool exists;
    }

    function getLaunchedToken(address token) external view returns (LaunchedToken memory);

    /// The v4 hook every graduated Pons pool is keyed by.
    function memeHook() external view returns (address);

    /// The Uniswap v4 PoolManager every graduated Pons pool lives in.
    function poolManager() external view returns (address);

    /// Opens a swept launch's v4 pool. Anyone may call it.
    function createGraduatedPool(address token) external;
}

interface IPonsCurve {
    /// `msg.value` must equal `quoteIn`. A buy past what the curve has left is filled up to it
    /// and the rest is refunded to `msg.sender`.
    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient)
        external
        payable
        returns (uint256 tokensOut);

    /// The sniping tax a buy for `recipient` would pay now, in bps; zero once the launch's
    /// opening seconds have passed.
    function currentSnipeTaxBps(address recipient) external view returns (uint256);
}
