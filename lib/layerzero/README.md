# Pinned LayerZero Solidity sources

These files are an unmodified import closure from official npm package archives. `sources.json` records each archive's exact version, SHA-512 integrity, source SHA-256 hashes, and published Git revision where supplied. Only imported Solidity files are retained.

- `@layerzerolabs/oft-evm` 4.0.1
- `@layerzerolabs/oapp-evm` 0.4.1
- `@layerzerolabs/lz-evm-protocol-v2` 3.0.168
- `@layerzerolabs/lz-evm-messagelib-v2` 3.0.168
- `solidity-bytes-utils` 0.8.4
- `@openzeppelin/contracts` 4.9.6, scoped only to LayerZero protocol sources

Application OFT contracts use the repository's existing OpenZeppelin 5 dependency. The official EndpointV2 used by the tests requires the OpenZeppelin 4 constructor contract; a context-specific Foundry remapping preserves both versions without modifying either upstream source.

The archive manifest also records the inspected LayerZero v1 package; no files from it are currently needed by this closure. Upstream sources: [devtools](https://github.com/LayerZero-Labs/devtools), [LayerZero-v2](https://github.com/LayerZero-Labs/LayerZero-v2), [solidity-bytes-utils](https://github.com/GNSPS/solidity-bytes-utils), and [OpenZeppelin](https://github.com/OpenZeppelin/openzeppelin-contracts).
