// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// Exact v4 release creation code, built under `[profile.bridge]` (no metadata trailer), so the same
// bytes come out of any checkout: `FOUNDRY_PROFILE=bridge forge build`. The v3 release's pins were
// path-dependent (built from /private/tmp/ripples-release-build/contracts); the live v3 registrars
// keep accepting those bytes, this file describes the next registrars. CrosscurrentRegistrar tests
// reject stale pins.
library BridgeBytecode {
    bytes32 internal constant ADAPTER =
        0x00c37754d1ca7369cb16a82ca4f2affaf2768536a80b647d59dce181f191a46d;
    bytes32 internal constant OFT =
        0xbf219647394cc636c5637047ba0815500cea61bc362120b81546037d925ad4c5;
}
