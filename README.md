# Ripples contracts

Solidity source for the Ripples launchpad on Robinhood Chain, Base, Ethereum and Arc. A launch creates a
fixed-supply token with a market built into it, and it can carry an NFT collection tied to that market. On
Robinhood Chain, a market launched since 2 November 2026 adds part of every trade fee to liquidity locked in
its own pool. A market can also pay its creator income to whoever holds an NFT, and the income follows that NFT
from holder to holder.

Ripples runs on Solana as well. That program is not in this repository.

## Deployed

Verify deployed bytecode against the verified sources before trusting an address. This tree is the source as
it stands today; a contract deployed earlier was compiled from the source as it stood on its deploy date. Every
address below had code on its chain on 4 November 2026. [ripples.run/docs#proof](https://ripples.run/docs#proof)
lists the addresses a launch depends on, read live from the chain.

### Robinhood Chain, chain 4663

A Uniswap v4 pool's hook is part of its key, so every market stays on the hook it launched with. Each set below
keeps serving the markets it made.

**Markets that build their own liquidity, from 2 November 2026.** Launches created on ripples.run use the first factory, in place since 3 November 2026: it holds a launch's reserved supply in the pool manager as claims of the launch's locker. The second factory keeps the markets it opened before then. New Crosscurrents open on the first pair of fill factories, in place since 4 November 2026.

| | |
| --- | --- |
| Token launch factory | [`0x8C43801Fe498B9C400F1D376198727Ecf8AfCAC6`](https://robinhoodchain.blockscout.com/address/0x8C43801Fe498B9C400F1D376198727Ecf8AfCAC6) |
| Settlement library | [`0xFeac49FB61Ad9c3A0BEa7aDFa687fBEE7fA26A5f`](https://robinhoodchain.blockscout.com/address/0xFeac49FB61Ad9c3A0BEa7aDFa687fBEE7fA26A5f) |
| Locker deployer library | [`0x136c2e43c7D4a709Fd73B795F4c882b7fcbA6ca3`](https://robinhoodchain.blockscout.com/address/0x136c2e43c7D4a709Fd73B795F4c882b7fcbA6ca3) |
| Pool deployer library | [`0xd82E8700DbF64B6bE8ec98EAf503F23855F38BB5`](https://robinhoodchain.blockscout.com/address/0xd82E8700DbF64B6bE8ec98EAf503F23855F38BB5) |
| Token launch factory, 2 November 2026 | [`0x2F112B9bAbFCc9391B4fEf6758d423B2f4477F92`](https://robinhoodchain.blockscout.com/address/0x2F112B9bAbFCc9391B4fEf6758d423B2f4477F92) |
| Hook | [`0xBA7401628167fbcd8f9db9F6ad2dDA72aB41EAcc`](https://robinhoodchain.blockscout.com/address/0xBA7401628167fbcd8f9db9F6ad2dDA72aB41EAcc) |
| Quote registry | [`0x5c00D01b8DDd8Fefc11440630D0aBE11a191f6Dd`](https://robinhoodchain.blockscout.com/address/0x5c00D01b8DDd8Fefc11440630D0aBE11a191f6Dd) |
| Launch lens | [`0xfb984da29687958d18b5E4B42b2831356D08Da8b`](https://robinhoodchain.blockscout.com/address/0xfb984da29687958d18b5E4B42b2831356D08Da8b) |
| Launch router | [`0xB4404fA2Ed7fa9bB512fD2EFEb234EE32fFBFBf9`](https://robinhoodchain.blockscout.com/address/0xB4404fA2Ed7fa9bB512fD2EFEb234EE32fFBFBf9) |
| Holder share factory | [`0x2db6f11373C99840c58F7087236EddC8e975EC49`](https://robinhoodchain.blockscout.com/address/0x2db6f11373C99840c58F7087236EddC8e975EC49) |
| Crosscurrent fill factory | [`0xF589ED06C61f00B31AD2F15699375cA3305E61ab`](https://robinhoodchain.blockscout.com/address/0xF589ED06C61f00B31AD2F15699375cA3305E61ab) |
| Crosscurrent fill factory, token and collection | [`0x84Cf592edbd6950CefF482ca62b0B66033d1b42C`](https://robinhoodchain.blockscout.com/address/0x84Cf592edbd6950CefF482ca62b0B66033d1b42C) |
| Crosscurrent fill factory, 2 November 2026 | [`0xe43F53A4D4A62Aa4355Bb5418EE58724aa0c165F`](https://robinhoodchain.blockscout.com/address/0xe43F53A4D4A62Aa4355Bb5418EE58724aa0c165F) |
| Crosscurrent fill factory, token and collection, 2 November 2026 | [`0x1ba11b36dB5DF64e701cA12495615F3755b01746`](https://robinhoodchain.blockscout.com/address/0x1ba11b36dB5DF64e701cA12495615F3755b01746) |

**The $RIPPLES buyback, from 2 November 2026.** Part of the platform's share of each trade fee buys $RIPPLES and adds it, with WETH, to a full-range position owned by the dead address, so it can never be withdrawn.

| | |
| --- | --- |
| Buyback | [`0x4B2B547688a7D39512937aD9583315619c3Ce711`](https://robinhoodchain.blockscout.com/address/0x4B2B547688a7D39512937aD9583315619c3Ce711) |
| Buyback router, markets settled in an approved token | [`0xbc3940Ef143fb3C064a238805A31c18945be1C60`](https://robinhoodchain.blockscout.com/address/0xbc3940Ef143fb3C064a238805A31c18945be1C60) |
| Buyback router, markets settled in ETH | [`0x18119c6Fe2B338c3f1ee2c07d656C6E5fD12226C`](https://robinhoodchain.blockscout.com/address/0x18119c6Fe2B338c3f1ee2c07d656C6E5fD12226C) |

**Markets with a standard locked position, from 12 October 2026.** A graduated market's permanent position is a Uniswap v4 position NFT owned by the dead address. The five factories marked first opened the set; their markets trade on the same hooks.

| | |
| --- | --- |
| Token launch factory | [`0xc360fcEAA5587fAa405Aeabc059375eF48D9d634`](https://robinhoodchain.blockscout.com/address/0xc360fcEAA5587fAa405Aeabc059375eF48D9d634) |
| Token launch factory, Founders Window and X launches | [`0x0a44095245b56EeAE811e2a9eA09E2E564D628cE`](https://robinhoodchain.blockscout.com/address/0x0a44095245b56EeAE811e2a9eA09E2E564D628cE) |
| Token and collection factory, X launches | [`0xD65375C0D0619e14C063C87841124251352DD869`](https://robinhoodchain.blockscout.com/address/0xD65375C0D0619e14C063C87841124251352DD869) |
| Token and collection factory with a stock route, X launches | [`0xBED80d2891Bba0552CaC201916f50584C561Abd1`](https://robinhoodchain.blockscout.com/address/0xBED80d2891Bba0552CaC201916f50584C561Abd1) |
| Token and collection factory with several stock routes, X launches | [`0x9f367bc6aa5Aad2b7A94787D33B082d2F55e5373`](https://robinhoodchain.blockscout.com/address/0x9f367bc6aa5Aad2b7A94787D33B082d2F55e5373) |
| Hook | [`0x237268690BD24EAaf06AceF14b2b58f75Ac52aCc`](https://robinhoodchain.blockscout.com/address/0x237268690BD24EAaf06AceF14b2b58f75Ac52aCc) |
| Creator-tax hook | [`0xfE6538c38b099eEEAADceB870cd5BA253231Aacc`](https://robinhoodchain.blockscout.com/address/0xfE6538c38b099eEEAADceB870cd5BA253231Aacc) |
| Launch lens | [`0x227bc5696DA24caC48194aFcd493070631c41099`](https://robinhoodchain.blockscout.com/address/0x227bc5696DA24caC48194aFcd493070631c41099) |
| Launch router | [`0xCC482520341eF348Ae23dd04dcd4d30fAB384567`](https://robinhoodchain.blockscout.com/address/0xCC482520341eF348Ae23dd04dcd4d30fAB384567) |
| Launch lens, creator-tax hook | [`0x4E2c313a8853d08F34c0F2343c0b6463FED939B2`](https://robinhoodchain.blockscout.com/address/0x4E2c313a8853d08F34c0F2343c0b6463FED939B2) |
| Launch router, creator-tax hook | [`0x050A24a0389Ac008207219e34a047Ab9A39Ee6dA`](https://robinhoodchain.blockscout.com/address/0x050A24a0389Ac008207219e34a047Ab9A39Ee6dA) |
| Holder share factory | [`0xFf3b7d6aE6fcBBa52FfbA85f8B3ef4Bcc274B6c3`](https://robinhoodchain.blockscout.com/address/0xFf3b7d6aE6fcBBa52FfbA85f8B3ef4Bcc274B6c3) |
| Holder share factory, creator tax | [`0x9a170E25768FEAb4626E7A8408e38f9669657bC8`](https://robinhoodchain.blockscout.com/address/0x9a170E25768FEAb4626E7A8408e38f9669657bC8) |
| Token launch factory, first | [`0x2F450868177B3147b39403D413BE7cbd4761690E`](https://robinhoodchain.blockscout.com/address/0x2F450868177B3147b39403D413BE7cbd4761690E) |
| Token launch factory, Founders Window and X launches, first | [`0x7231e86E7544BDEDd43F63731EC1685095655C37`](https://robinhoodchain.blockscout.com/address/0x7231e86E7544BDEDd43F63731EC1685095655C37) |
| Token and collection factory, X launches, first | [`0xbe556F8964d31e7C10A81aaB544560BFb4A2A311`](https://robinhoodchain.blockscout.com/address/0xbe556F8964d31e7C10A81aaB544560BFb4A2A311) |
| Token and collection factory with a stock route, first | [`0xb827a3371CA28AE23A2Ebb197B46f4e6988cFb21`](https://robinhoodchain.blockscout.com/address/0xb827a3371CA28AE23A2Ebb197B46f4e6988cFb21) |
| Token and collection factory with several stock routes, first | [`0x7fe29a0E898aE3aE3C1fa982D0457AA422e06099`](https://robinhoodchain.blockscout.com/address/0x7fe29a0E898aE3aE3C1fa982D0457AA422e06099) |

**Launches requested on X, from 10 October 2026.** A token with its own collection, made from a post. A standalone collection requested on X is a `TweetCollection` of its own, deployed for that request.

| | |
| --- | --- |
| Token and collection factory | [`0x40591E5B56C4aCc263B819DCE6A3b7A669d63679`](https://robinhoodchain.blockscout.com/address/0x40591E5B56C4aCc263B819DCE6A3b7A669d63679) |
| Collection deployer (library) | [`0x76c42827c73839e1b0b69a2245aa2ec7A4F0d3fB`](https://robinhoodchain.blockscout.com/address/0x76c42827c73839e1b0b69a2245aa2ec7A4F0d3fB) |
| Token and collection factory with a stock route | [`0xF9318D1eA3437eF3866b63d3eE380e0e333AeA16`](https://robinhoodchain.blockscout.com/address/0xF9318D1eA3437eF3866b63d3eE380e0e333AeA16) |
| Stock mint converter | [`0x88341b932A60BC64D182fF82B3AbD167E9A80Da4`](https://robinhoodchain.blockscout.com/address/0x88341b932A60BC64D182fF82B3AbD167E9A80Da4) |
| Stock collection deployer (library) | [`0xAea1636654Ae0298c34F7c705B4a5E9937815F43`](https://robinhoodchain.blockscout.com/address/0xAea1636654Ae0298c34F7c705B4a5E9937815F43) |
| Token and collection factory with several stock routes | [`0x3e612439899524E296a4D002D5C8d0D4be82D1a2`](https://robinhoodchain.blockscout.com/address/0x3e612439899524E296a4D002D5C8d0D4be82D1a2) |
| Stock route deployer | [`0x248b42aFdfE380d9223B6a69B60DA3B704b8abC4`](https://robinhoodchain.blockscout.com/address/0x248b42aFdfE380d9223B6a69B60DA3B704b8abC4) |
| Creator-tax hook | [`0xC759358c6b68085b2D7Ed71DE137f47766F36AcC`](https://robinhoodchain.blockscout.com/address/0xC759358c6b68085b2D7Ed71DE137f47766F36AcC) |
| Launch lens, creator-tax hook | [`0x7fe9c0799C15cB782C44639053C6dDdeA48dF4Fc`](https://robinhoodchain.blockscout.com/address/0x7fe9c0799C15cB782C44639053C6dDdeA48dF4Fc) |
| Launch router, creator-tax hook | [`0xE4487977DfFcf58455f351377F62ced4a2f28a1e`](https://robinhoodchain.blockscout.com/address/0xE4487977DfFcf58455f351377F62ced4a2f28a1e) |
| Holder share factory, creator tax | [`0x70d48CD6B3cb40E09BD7e2DC43624AE0A3d112e0`](https://robinhoodchain.blockscout.com/address/0x70d48CD6B3cb40E09BD7e2DC43624AE0A3d112e0) |

**Markets settled in ETH, from 2 October 2026.** Every create on the first two factories takes a salt, so the token lands at an address mined for its creator.

| | |
| --- | --- |
| Token launch factory | [`0xb5B8179F6a881c67d938f66Fa767A08421d7AAB9`](https://robinhoodchain.blockscout.com/address/0xb5B8179F6a881c67d938f66Fa767A08421d7AAB9) |
| Founders Window token launch factory | [`0x085c4932d0A5e1B2D86318738427928e9D574a05`](https://robinhoodchain.blockscout.com/address/0x085c4932d0A5e1B2D86318738427928e9D574a05) |
| Token launch factory, first ETH pair | [`0xF7653D220Ea47d17b88A99CbEB112cAfF2B335e7`](https://robinhoodchain.blockscout.com/address/0xF7653D220Ea47d17b88A99CbEB112cAfF2B335e7) |
| Founders Window factory, first ETH pair | [`0x0b8fDb549E2e5881997Ac98293AC0429393E9151`](https://robinhoodchain.blockscout.com/address/0x0b8fDb549E2e5881997Ac98293AC0429393E9151) |
| Hook | [`0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC`](https://robinhoodchain.blockscout.com/address/0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC) |
| Quote registry | [`0x06204B55AD0f2BEcC132a81Ab74924FEf3B2f1b9`](https://robinhoodchain.blockscout.com/address/0x06204B55AD0f2BEcC132a81Ab74924FEf3B2f1b9) |
| Launch lens | [`0x1Aaa54Fe42ac0d2942bE2c651FE0C23c169d5b1F`](https://robinhoodchain.blockscout.com/address/0x1Aaa54Fe42ac0d2942bE2c651FE0C23c169d5b1F) |
| Launch router | [`0xd53b4a6d3076e7ceF2BbD713f035d2aADC29FD5D`](https://robinhoodchain.blockscout.com/address/0xd53b4a6d3076e7ceF2BbD713f035d2aADC29FD5D) |
| Salted token deployer (library) | [`0x3BD174314596DFf8fC797509fBd29B6952677360`](https://robinhoodchain.blockscout.com/address/0x3BD174314596DFf8fC797509fBd29B6952677360) |
| Crosscurrent fill factory | [`0xE5d1b5C00b983481B1B2a8193155076a341BAe00`](https://robinhoodchain.blockscout.com/address/0xE5d1b5C00b983481B1B2a8193155076a341BAe00) |
| Crosscurrent fill factory, token and collection | [`0xa7d2b6fd08f6793B7D343441D4D832243Ee29267`](https://robinhoodchain.blockscout.com/address/0xa7d2b6fd08f6793B7D343441D4D832243Ee29267) |

Markets settled in an approved token, from 27 September 2026.

| | |
| --- | --- |
| Quote-fee factory | [`0x66112C2c987eD7A366715bD28CCc0DF629813206`](https://robinhoodchain.blockscout.com/address/0x66112C2c987eD7A366715bD28CCc0DF629813206) |
| Founders Window factory | [`0x1C4032F557621D3b77E11748706BEfd26F3b6ef4`](https://robinhoodchain.blockscout.com/address/0x1C4032F557621D3b77E11748706BEfd26F3b6ef4) |
| Quote-fee hook | [`0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC`](https://robinhoodchain.blockscout.com/address/0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC) |
| Quote-fee registry | [`0xEC15F3889ef3BDa7D1599Cd743ba67B3E36F2D9C`](https://robinhoodchain.blockscout.com/address/0xEC15F3889ef3BDa7D1599Cd743ba67B3E36F2D9C) |
| Launch lens | [`0x1Aaa54Fe42ac0d2942bE2c651FE0C23c169d5b1F`](https://robinhoodchain.blockscout.com/address/0x1Aaa54Fe42ac0d2942bE2c651FE0C23c169d5b1F) |
| Launch router | [`0x0e558e1e65BD1850730A3B4a89654c066fC035B7`](https://robinhoodchain.blockscout.com/address/0x0e558e1e65BD1850730A3B4a89654c066fC035B7) |

The first quote-fee set, 16 September 2026. Its markets trade on these.

| | |
| --- | --- |
| Quote-fee hook | [`0x5Df831cbb133191E06a9088AEb98b0C5Fa1beacC`](https://robinhoodchain.blockscout.com/address/0x5Df831cbb133191E06a9088AEb98b0C5Fa1beacC) |
| Quote-fee factory | [`0x33C7445d8D2f1EAB28ac5ad94B66C8b46645D5C4`](https://robinhoodchain.blockscout.com/address/0x33C7445d8D2f1EAB28ac5ad94B66C8b46645D5C4) |
| Quote-fee registry | [`0xcaE4F123a9C310A66E7fB654cb935247Ab8134c9`](https://robinhoodchain.blockscout.com/address/0xcaE4F123a9C310A66E7fB654cb935247Ab8134c9) |
| Quote-fee launch lens | [`0x7752b56994E5800b9A2AD61420EC0Bb1173f0fC0`](https://robinhoodchain.blockscout.com/address/0x7752b56994E5800b9A2AD61420EC0Bb1173f0fC0) |
| Quote-fee launch router | [`0x2bF8081c38bF6Edc904D02550cfAF142740c0F73`](https://robinhoodchain.blockscout.com/address/0x2bF8081c38bF6Edc904D02550cfAF142740c0F73) |

The launch hook, home of $RIPPLES and $KOI.

| | |
| --- | --- |
| Token launch factory | [`0xE89C1b33B6C2505414667bE7E5084774a72150e1`](https://robinhoodchain.blockscout.com/address/0xE89C1b33B6C2505414667bE7E5084774a72150e1) |
| Token launch factory, $RIPPLES | [`0x149eB358fF19056c0952577fb248C7f7c861eCaF`](https://robinhoodchain.blockscout.com/address/0x149eB358fF19056c0952577fb248C7f7c861eCaF) |
| Token launch factory, earliest | [`0xF028b278fE0b3EE72104902a4456a10a2E7Bd541`](https://robinhoodchain.blockscout.com/address/0xF028b278fE0b3EE72104902a4456a10a2E7Bd541) |
| Launchpad factory | [`0x5136aBf2F4059E390459a7dc9FAD4b0859834894`](https://robinhoodchain.blockscout.com/address/0x5136aBf2F4059E390459a7dc9FAD4b0859834894) |
| Launch hook | [`0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4`](https://robinhoodchain.blockscout.com/address/0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4) |
| Quote registry | [`0x2BA6B82cD29Bf81DD26691Bd9625B0942527E9Ba`](https://robinhoodchain.blockscout.com/address/0x2BA6B82cD29Bf81DD26691Bd9625B0942527E9Ba) |
| Launch lens | [`0x5E16EA0A8910053c333383CF8eb13369eFb5c0b8`](https://robinhoodchain.blockscout.com/address/0x5E16EA0A8910053c333383CF8eb13369eFb5c0b8) |
| Launch router | [`0x22DB9B2c6C6DB56ABC3fc196E4bC1FBb9c4338a6`](https://robinhoodchain.blockscout.com/address/0x22DB9B2c6C6DB56ABC3fc196E4bC1FBb9c4338a6) |

**Collections, priced in ETH.** New drops are created on the first factory, from 1 November 2026. Drops made on the one before it keep minting.

| | |
| --- | --- |
| Collection factory | [`0xF4e4DD5A1587a32982Fc33898ACD1dF676a3ad7D`](https://robinhoodchain.blockscout.com/address/0xF4e4DD5A1587a32982Fc33898ACD1dF676a3ad7D) |
| Collection deployer (library) | [`0x4769998b1770F7d385DEb7a26C4B3e0c037A976E`](https://robinhoodchain.blockscout.com/address/0x4769998b1770F7d385DEb7a26C4B3e0c037A976E) |
| Collection factory, 14 October 2026 | [`0x30F572CCb4713F562F239CDdF644CDFB0251ca39`](https://robinhoodchain.blockscout.com/address/0x30F572CCb4713F562F239CDdF644CDFB0251ca39) |

**Upwell, from 24 October 2026.** A collection for a coin launched on Pons. Every mint buys the coin for the minter.

| | |
| --- | --- |
| Upwell factory | [`0x48Fb81eEaDC1A8Af9037abD7B23DCc2aF8554e33`](https://robinhoodchain.blockscout.com/address/0x48Fb81eEaDC1A8Af9037abD7B23DCc2aF8554e33) |
| Pons venue | [`0x61E8c408750FB6b608f58F6AF8Df30DE2F792b32`](https://robinhoodchain.blockscout.com/address/0x61E8c408750FB6b608f58F6AF8Df30DE2F792b32) |
| Collection deployer (library) | [`0xfAFbfC73C0f6c343227bc6C2e2c89bea3c88991C`](https://robinhoodchain.blockscout.com/address/0xfAFbfC73C0f6c343227bc6C2e2c89bea3c88991C) |

**Launches on credit, from 1 November 2026.** An ERC-8004 agent can pay for its launch from a credit line on Priors, the lender. The market's creator income goes to a repay-first payee, which repays the loan before it pays the agent's owner.

| | |
| --- | --- |
| Priors creditor | [`0x0DB66B4138F1D53e0bb6eAdF7E229299961F5488`](https://robinhoodchain.blockscout.com/address/0x0DB66B4138F1D53e0bb6eAdF7E229299961F5488) |
| Repay-first payee factory (ERC-8464 draft) | [`0xb9059d1406C8F7Ca0446CEb3D3974a07363b59c1`](https://robinhoodchain.blockscout.com/address/0xb9059d1406C8F7Ca0446CEb3D3974a07363b59c1) |
| USDG to ETH swap | [`0xd9B687dbC115F86D309D66A14206bC39D060e38d`](https://robinhoodchain.blockscout.com/address/0xd9B687dbC115F86D309D66A14206bC39D060e38d) |
| Ripples root on Priors | [`0x960D99fDB77c70E764209255EB32de2fe4C0BAFF`](https://robinhoodchain.blockscout.com/address/0x960D99fDB77c70E764209255EB32de2fe4C0BAFF) |
| Liquidity lock reader (ERC-8463 draft) | [`0xEB4a6176249a039A566b384b8d57d6Df898a92Fe`](https://robinhoodchain.blockscout.com/address/0xEB4a6176249a039A566b384b8d57d6Df898a92Fe) |

Holders, agents and Wake.

| | |
| --- | --- |
| Holder share factory | [`0x48eBd2b9d44663BfbBd5eD869ac577e802F75B7d`](https://robinhoodchain.blockscout.com/address/0x48eBd2b9d44663BfbBd5eD869ac577e802F75B7d) |
| Holder rewards factory (launch hook) | [`0x1CF47470213C2b22d1e72aD24aA977342FB85178`](https://robinhoodchain.blockscout.com/address/0x1CF47470213C2b22d1e72aD24aA977342FB85178) |
| Agent treasury factory | [`0x63A6b9469312bD9f8Dc26A2b1eb1135A9Bec42A1`](https://robinhoodchain.blockscout.com/address/0x63A6b9469312bD9f8Dc26A2b1eb1135A9Bec42A1) |
| Agent treasury factory, Founders Window | [`0xD4839d452A652Ac38E7F5243c8B3f15C788fEC52`](https://robinhoodchain.blockscout.com/address/0xD4839d452A652Ac38E7F5243c8B3f15C788fEC52) |
| Agent treasury factory, earlier | [`0xE7E2B4c0E5040C4740DF1217D7cbfE5A0586948D`](https://robinhoodchain.blockscout.com/address/0xE7E2B4c0E5040C4740DF1217D7cbfE5A0586948D) |
| Agent treasury factory, Founders Window, earlier | [`0xB0E1C67b9efA60AeF3DC344eF3291dc93e313Afa`](https://robinhoodchain.blockscout.com/address/0xB0E1C67b9efA60AeF3DC344eF3291dc93e313Afa) |
| Agent treasury factory, earlier | [`0x482E7158cE86D626ec8F3d3041064380d0A6fBDd`](https://robinhoodchain.blockscout.com/address/0x482E7158cE86D626ec8F3d3041064380d0A6fBDd) |
| Agent treasury factory, earliest | [`0x455DebE45bB6396E825fD70cAD04C995C2c2Ab88`](https://robinhoodchain.blockscout.com/address/0x455DebE45bB6396E825fD70cAD04C995C2c2Ab88) |
| Wake factory (AgentPayeeFactory) | [`0xf39cF6913cB357157b6785BFE913f63cb720fAC6`](https://robinhoodchain.blockscout.com/address/0xf39cF6913cB357157b6785BFE913f63cb720fAC6) |
| Shared wake factory (WakeSplitFactory) | [`0xa19D01D2F72c0981Cd73755a8Fb60B33B1837090`](https://robinhoodchain.blockscout.com/address/0xa19D01D2F72c0981Cd73755a8Fb60B33B1837090) |
| Stock link registry | [`0x471e818eF4bE09495593aaDC62c218E0D035fC34`](https://robinhoodchain.blockscout.com/address/0x471e818eF4bE09495593aaDC62c218E0D035fC34) |

Earlier Crosscurrent fill factories. A fill stays readable, and claimable or refundable, on the factory that made it.

| | |
| --- | --- |
| Fill factory | [`0xac7D946107d64ED930Ff1261404d3b0E20556E63`](https://robinhoodchain.blockscout.com/address/0xac7D946107d64ED930Ff1261404d3b0E20556E63) |
| Fill factory | [`0xc6ca96a76D51BE7C2092e0aDe08052ab7De08A87`](https://robinhoodchain.blockscout.com/address/0xc6ca96a76D51BE7C2092e0aDe08052ab7De08A87) |
| Fill factory | [`0x6559563302e5971E413461E494C2769a963D8ca9`](https://robinhoodchain.blockscout.com/address/0x6559563302e5971E413461E494C2769a963D8ca9) |
| Fill factory | [`0x50aaa7b0e3DaA989DdDF6E55bCd7cA6a647252B5`](https://robinhoodchain.blockscout.com/address/0x50aaa7b0e3DaA989DdDF6E55bCd7cA6a647252B5) |
| Fill factory | [`0xF0a47f68BB78d30551b4DDc0d8aB41a911c048F6`](https://robinhoodchain.blockscout.com/address/0xF0a47f68BB78d30551b4DDc0d8aB41a911c048F6) |
| Fill factory | [`0x0972009F404DddA4582d0CdBACc776BD37060496`](https://robinhoodchain.blockscout.com/address/0x0972009F404DddA4582d0CdBACc776BD37060496) |
| Fill factory, token and collection | [`0x8d279620fF2a678abD3E663da846a2C331243b4F`](https://robinhoodchain.blockscout.com/address/0x8d279620fF2a678abD3E663da846a2C331243b4F) |
| Fill factory, token and collection | [`0xffcD39866B78be6a4f8B7Ff39b980bD5aa528Ce9`](https://robinhoodchain.blockscout.com/address/0xffcD39866B78be6a4f8B7Ff39b980bD5aa528Ce9) |
| Fill factory, token and collection | [`0x01a699908625511485C8e58e32A76b627d0cB73E`](https://robinhoodchain.blockscout.com/address/0x01a699908625511485C8e58e32A76b627d0cB73E) |
| Fill factory, token and collection | [`0x03dc47bb4B97fb0E347CE0E0c631c0d930Edf763`](https://robinhoodchain.blockscout.com/address/0x03dc47bb4B97fb0E347CE0E0c631c0d930Edf763) |
| Fill factory, token and collection | [`0xf210d805D1A3C61977DE59938CaBCd4FC79e54Cc`](https://robinhoodchain.blockscout.com/address/0xf210d805D1A3C61977DE59938CaBCd4FC79e54Cc) |
| Fill factory, token and collection | [`0xd947e60480E0A2bc0EDcb15fAD4B114a9Ef4b590`](https://robinhoodchain.blockscout.com/address/0xd947e60480E0A2bc0EDcb15fAD4B114a9Ef4b590) |
| Agent fill factory | [`0xCdCA84dF5BcdAeb0fb0Fd2BAbF2887F7B387c08D`](https://robinhoodchain.blockscout.com/address/0xCdCA84dF5BcdAeb0fb0Fd2BAbF2887F7B387c08D) |
| Agent fill factory | [`0x350F7bB8Ed1dF1294337572CFa6D6aedf0A07A07`](https://robinhoodchain.blockscout.com/address/0x350F7bB8Ed1dF1294337572CFa6D6aedf0A07A07) |
| Agent fill factory | [`0x9B43249F312A38B26A91C0FaD80251e49528A786`](https://robinhoodchain.blockscout.com/address/0x9B43249F312A38B26A91C0FaD80251e49528A786) |
| Agent fill factory | [`0xfdBa150d6b52DBadB5fCAFEd93D64FE1A80C72F3`](https://robinhoodchain.blockscout.com/address/0xfdBa150d6b52DBadB5fCAFEd93D64FE1A80C72F3) |
| Agent fill factory | [`0x1A298E7Be5990d506fD46D0fe690b44D110CCB71`](https://robinhoodchain.blockscout.com/address/0x1A298E7Be5990d506fD46D0fe690b44D110CCB71) |

Bridged Crosscurrents. A bridged token moves through the contracts that made it, so earlier versions stay listed.

| | |
| --- | --- |
| Registrar | [`0xc88FB0F529F45612614f1FA26Da1B74e861E12Db`](https://robinhoodchain.blockscout.com/address/0xc88FB0F529F45612614f1FA26Da1B74e861E12Db) |
| Coordinator | [`0x5da1e60ad67842Bdb020D795fD9a12A0a6C9782D`](https://robinhoodchain.blockscout.com/address/0x5da1e60ad67842Bdb020D795fD9a12A0a6C9782D) |
| Market factory | [`0x00c36776E5D3e9d0a825521C8e7231c5E10450b3`](https://robinhoodchain.blockscout.com/address/0x00c36776E5D3e9d0a825521C8e7231c5E10450b3) |
| Registrar, earlier version | [`0x50119139f366E1932EAc0c0d955E5b69979EC4d7`](https://robinhoodchain.blockscout.com/address/0x50119139f366E1932EAc0c0d955E5b69979EC4d7) |
| Coordinator, earlier version | [`0xb9F2554Df52928Db76C475BE25c993733900De7c`](https://robinhoodchain.blockscout.com/address/0xb9F2554Df52928Db76C475BE25c993733900De7c) |
| Market factory, earlier version | [`0xF64d6f50f884eFeC402063cEDd648A8E70fb50Df`](https://robinhoodchain.blockscout.com/address/0xF64d6f50f884eFeC402063cEDd648A8E70fb50Df) |
| Registrar, first version | [`0xD7951a0311807Ebcf5488F2D0c1fbd99A672Ded7`](https://robinhoodchain.blockscout.com/address/0xD7951a0311807Ebcf5488F2D0c1fbd99A672Ded7) |
| Coordinator, first version | [`0x3c3087da50ba7a61716F97E05796FBfD7690d8eB`](https://robinhoodchain.blockscout.com/address/0x3c3087da50ba7a61716F97E05796FBfD7690d8eB) |
| Market factory, first version | [`0xbd3AE5229bbB346DDB113930A925bb73A4E2762d`](https://robinhoodchain.blockscout.com/address/0xbd3AE5229bbB346DDB113930A925bb73A4E2762d) |

Earlier fee contracts.

| | |
| --- | --- |
| Fee router, markets settled in ETH | [`0x52Eb066A860bd413924D57aE06f4e2824DeC443a`](https://robinhoodchain.blockscout.com/address/0x52Eb066A860bd413924D57aE06f4e2824DeC443a) |
| Founders Window fee router, markets settled in ETH | [`0x86418E3C5794cE2D6a7bF52f996De45c96368Be2`](https://robinhoodchain.blockscout.com/address/0x86418E3C5794cE2D6a7bF52f996De45c96368Be2) |
| Quote-fee router | [`0xC8842e8196E96Cef0988Cffb144722fDe8a8a684`](https://robinhoodchain.blockscout.com/address/0xC8842e8196E96Cef0988Cffb144722fDe8a8a684) |
| Founders Window quote-fee router | [`0x8d8DcC0024B178cccDA2602654d2F269998dBB9e`](https://robinhoodchain.blockscout.com/address/0x8d8DcC0024B178cccDA2602654d2F269998dBB9e) |
| Buyback burner | [`0xA206C88C69C241A8BdF02636b890E7573bFfC20f`](https://robinhoodchain.blockscout.com/address/0xA206C88C69C241A8BdF02636b890E7573bFfC20f) |
| Buyback venue | [`0x804D0569de5e273dE63e940B03C5630cAe1390D2`](https://robinhoodchain.blockscout.com/address/0x804D0569de5e273dE63e940B03C5630cAe1390D2) |
| Buyback venue (DevBurnVenue) | [`0xa0cc933de377fAD1447ACb892C691509e598B144`](https://robinhoodchain.blockscout.com/address/0xa0cc933de377fAD1447ACb892C691509e598B144) |
| Burn router | [`0x762c3A161965B9a8bb190c28d5FC7AFa7631D697`](https://robinhoodchain.blockscout.com/address/0x762c3A161965B9a8bb190c28d5FC7AFa7631D697) |
| Ops router | [`0xD07b32BECEaee0e23E88F892e81ee76CF9bED48E`](https://robinhoodchain.blockscout.com/address/0xD07b32BECEaee0e23E88F892e81ee76CF9bED48E) |

### Base, chain 8453

Markets on Base settle in ETH or in an approved coin.

| | |
| --- | --- |
| Quote-fee factory | [`0x646692e2740Ac4df664B3571a30e8Ce76446D154`](https://basescan.org/address/0x646692e2740Ac4df664B3571a30e8Ce76446D154) |
| Launchpad factory | [`0x3D7cCFc9Fa4EF92aC8B1C7cE2c1EB386188EDe5d`](https://basescan.org/address/0x3D7cCFc9Fa4EF92aC8B1C7cE2c1EB386188EDe5d) |
| Quote-fee hook | [`0x7979090fb5E1Eac5E76Aaf6Ec74bf2249Eb02acc`](https://basescan.org/address/0x7979090fb5E1Eac5E76Aaf6Ec74bf2249Eb02acc) |
| Quote-fee router | [`0xF25a688e44759C7989002FD97c20dB973d197EE8`](https://basescan.org/address/0xF25a688e44759C7989002FD97c20dB973d197EE8) |
| Quote registry | [`0xfDac70B5C21161b3362d3345d5c4ffC035a2E0E5`](https://basescan.org/address/0xfDac70B5C21161b3362d3345d5c4ffC035a2E0E5) |
| Launch lens | [`0x6B72cE7c7c5abc1801E1d00329cf19547722B314`](https://basescan.org/address/0x6B72cE7c7c5abc1801E1d00329cf19547722B314) |
| Launch router | [`0xF323d42E312623Be01b3C13322c193bcF730ae09`](https://basescan.org/address/0xF323d42E312623Be01b3C13322c193bcF730ae09) |
| Holder share factory | [`0xa39dcd9905765F1a85bFe45A9278E98b04Ee6f3a`](https://basescan.org/address/0xa39dcd9905765F1a85bFe45A9278E98b04Ee6f3a) |
| Holder rewards factory | [`0x5B77FDFFa46e487a74747A8990853E96E130F0e3`](https://basescan.org/address/0x5B77FDFFa46e487a74747A8990853E96E130F0e3) |
| Wake factory (AgentPayeeFactory) | [`0x9478B94B71Df9ACF0d300D782144C720528aC086`](https://basescan.org/address/0x9478B94B71Df9ACF0d300D782144C720528aC086) |
| Shared wake factory (WakeSplitFactory) | [`0xe1F25174e20FAe6351cF1341E076D0cbb4dbbBf8`](https://basescan.org/address/0xe1F25174e20FAe6351cF1341E076D0cbb4dbbBf8) |
| Buyback, earlier | [`0x2a3f24c4426f341E55655992b5d9Dd62e249F23B`](https://basescan.org/address/0x2a3f24c4426f341E55655992b5d9Dd62e249F23B) |

**Upwell on Base, from 27 October 2026.** A collection for a coin launched on Clanker. Every mint buys the coin for the minter.

| | |
| --- | --- |
| Upwell factory | [`0x93cDB0F8CfCA881D35745dF1bFAaB915AeD386CF`](https://basescan.org/address/0x93cDB0F8CfCA881D35745dF1bFAaB915AeD386CF) |
| Clanker venue | [`0xC2cdE7d957b432e8cdEac049BEA856F122538c4c`](https://basescan.org/address/0xC2cdE7d957b432e8cdEac049BEA856F122538c4c) |
| Collection deployer (library) | [`0xBFAaeaA7Cb053f5723a3F3b5025c9B7138F5287F`](https://basescan.org/address/0xBFAaeaA7Cb053f5723a3F3b5025c9B7138F5287F) |

### Ethereum, chain 1

Markets on Ethereum settle in ETH.

| | |
| --- | --- |
| Token launch factory | [`0xA5F93191A044440fb016D30c399cbf31203efd64`](https://etherscan.io/address/0xA5F93191A044440fb016D30c399cbf31203efd64) |
| Hook | [`0x8b9921768cbB89267dC905e59ad396AeA37fEAcC`](https://etherscan.io/address/0x8b9921768cbB89267dC905e59ad396AeA37fEAcC) |
| Fee router | [`0x589Bb0023CC9254D49e9E491e5962474D65F7d14`](https://etherscan.io/address/0x589Bb0023CC9254D49e9E491e5962474D65F7d14) |
| Quote registry | [`0x97C58c20975106e74Eb6cfb78A136966DD8B95d9`](https://etherscan.io/address/0x97C58c20975106e74Eb6cfb78A136966DD8B95d9) |
| Launch lens | [`0xB49c235809A1555ABCF4503F5ca02562b3D6Ff8A`](https://etherscan.io/address/0xB49c235809A1555ABCF4503F5ca02562b3D6Ff8A) |
| Launch router | [`0x9F9Ed4198ab1b8e3350872A3040FFa6e927a6932`](https://etherscan.io/address/0x9F9Ed4198ab1b8e3350872A3040FFa6e927a6932) |
| Holder share factory | [`0xcC91Eb9e5082D8C2002F203F71C82cdE6f54bcfc`](https://etherscan.io/address/0xcC91Eb9e5082D8C2002F203F71C82cdE6f54bcfc) |
| Buyback, earlier | [`0x2a3f24c4426f341E55655992b5d9Dd62e249F23B`](https://etherscan.io/address/0x2a3f24c4426f341E55655992b5d9Dd62e249F23B) |

### Arc, chain 5042

Markets on Arc settle in USDC.

| | |
| --- | --- |
| Token launch factory | [`0xB542F751C031F242F2E8E1C5d69BA9F198F3eEce`](https://explorer.arc.io/address/0xB542F751C031F242F2E8E1C5d69BA9F198F3eEce) |
| Launchpad factory | [`0x5eE7412B35D54DF854006E21392945c6DE63C637`](https://explorer.arc.io/address/0x5eE7412B35D54DF854006E21392945c6DE63C637) |
| Launch hook | [`0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4`](https://explorer.arc.io/address/0xaF59944A7d03B914567cb0272b7E588A7aE7AAC4) |
| Quote registry | [`0xB708BD88C8A1B6Da7aAFc60B96d59A15740B8114`](https://explorer.arc.io/address/0xB708BD88C8A1B6Da7aAFc60B96d59A15740B8114) |
| Launch lens | [`0x834a06DCD27eb9f588241EBe06e715809c258123`](https://explorer.arc.io/address/0x834a06DCD27eb9f588241EBe06e715809c258123) |
| Launch router | [`0xb6CBF1218F0A449CDC51613aDE740406Be860B55`](https://explorer.arc.io/address/0xb6CBF1218F0A449CDC51613aDE740406Be860B55) |
| Crosscurrent fill factory | [`0x099497c05B21c03787A3dAaB6f6b973D66Ea0389`](https://explorer.arc.io/address/0x099497c05B21c03787A3dAaB6f6b973D66Ea0389) |
| Crosscurrent fill factory, token and collection | [`0xaD1416a5882e5A558df4a38BF22B760B3BD5E1A6`](https://explorer.arc.io/address/0xaD1416a5882e5A558df4a38BF22B760B3BD5E1A6) |
| Crosscurrent agent factory | [`0x865f71180eA77EAC098f1A01215b0017b8ffCab9`](https://explorer.arc.io/address/0x865f71180eA77EAC098f1A01215b0017b8ffCab9) |
| Holder rewards factory | [`0xe5853090DA48bE24e43CE7cB9A132abd66A854f3`](https://explorer.arc.io/address/0xe5853090DA48bE24e43CE7cB9A132abd66A854f3) |
| Bridged Crosscurrent registrar | [`0x2d7CcA83775a6166130C98EBCaFC958CAa72b4eD`](https://explorer.arc.io/address/0x2d7CcA83775a6166130C98EBCaFC958CAa72b4eD) |
| Bridged Crosscurrent coordinator | [`0xea09a18EEf32C45566b976E562cc598E22a078e2`](https://explorer.arc.io/address/0xea09a18EEf32C45566b976E562cc598E22a078e2) |
| Bridged Crosscurrent market factory | [`0x009a36f629619096dBF4EF47ec2d9c04e3a7Bd7f`](https://explorer.arc.io/address/0x009a36f629619096dBF4EF47ec2d9c04e3a7Bd7f) |
| Bridged Crosscurrent registrar, earlier version | [`0x3dE1A4b2A92A517091064DB1dE74857608aB41D3`](https://explorer.arc.io/address/0x3dE1A4b2A92A517091064DB1dE74857608aB41D3) |
| Bridged Crosscurrent coordinator, earlier version | [`0xB0EB026268CCb9082De27c1BD8D55a8aEc2a40c5`](https://explorer.arc.io/address/0xB0EB026268CCb9082De27c1BD8D55a8aEc2a40c5) |
| Bridged Crosscurrent market factory, earlier version | [`0x130A35F35924cdB6AF44f6B7f9e0b4734bDDb66A`](https://explorer.arc.io/address/0x130A35F35924cdB6AF44f6B7f9e0b4734bDDb66A) |
| Bridged Crosscurrent registrar, first version | [`0x64174975C9c2Cb7908D1D6deC958061BCF0282C1`](https://explorer.arc.io/address/0x64174975C9c2Cb7908D1D6deC958061BCF0282C1) |
| Bridged Crosscurrent coordinator, first version | [`0xe399dd4823Ad9E23d96EB3CC8BDD662932F9D8E1`](https://explorer.arc.io/address/0xe399dd4823Ad9E23d96EB3CC8BDD662932F9D8E1) |
| Bridged Crosscurrent market factory, first version | [`0x8f953B865a5a604e9A7Dbbea0cD8DA5f5416fd97`](https://explorer.arc.io/address/0x8f953B865a5a604e9A7Dbbea0cD8DA5f5416fd97) |

Earlier Crosscurrent fill factories on Arc.

| | |
| --- | --- |
| Fill factory | [`0xc3Cf8fB9618FCf66D8066be4B64fe80f7B2042Aa`](https://explorer.arc.io/address/0xc3Cf8fB9618FCf66D8066be4B64fe80f7B2042Aa) |
| Fill factory | [`0xbC68c47bc35B1A9B16E1F4fCC4DCF04CBB33bAaF`](https://explorer.arc.io/address/0xbC68c47bc35B1A9B16E1F4fCC4DCF04CBB33bAaF) |
| Fill factory, token and collection | [`0x34A217F5642e66566ba6e1d89D521044f20c7AC4`](https://explorer.arc.io/address/0x34A217F5642e66566ba6e1d89D521044f20c7AC4) |
| Fill factory, token and collection | [`0x4dB71ab741Bd83Ee4A8275941b7815dE6A3D700F`](https://explorer.arc.io/address/0x4dB71ab741Bd83Ee4A8275941b7815dE6A3D700F) |
| Agent factory | [`0x23823e042943270fC4EAE30CBeB46EEcbb80767a`](https://explorer.arc.io/address/0x23823e042943270fC4EAE30CBeB46EEcbb80767a) |
| Agent factory | [`0x5264F8860cC05d8e3f1BC200510a1d01338a29c1`](https://explorer.arc.io/address/0x5264F8860cC05d8e3f1BC200510a1d01338a29c1) |

## How a launch works

A launch is a Uniswap v4 pool from its first trade. The hook every market trades through prices the curve,
charges the trade fee, and keeps the ledger each party is paid from. `LaunchHook` serves the first markets.
`QuoteFeeHook`, from 16 September 2026, takes its fee from the quote side of each swap, and `CreatorTaxShareHook`
does the same with a fixed share of the creator's tax set aside for holders. A factory validates a launch and checks the
arithmetic of its supply before anything is deployed: `TokenLaunchFactory`, `QuoteFeeFactory`, or
`EtherLaunchFactory` for a market settled in its chain's own ETH, which takes the launch fee and any opening buy
as the value of the create itself. `LPLocker`, or `EtherLocker` on an ETH market, holds the pool position and
settles graduation, when the raise and the reserved supply move into the permanent position and lock.

`FeeLiquidityHook` serves the markets launched on Robinhood Chain from 2 November 2026. It splits the trade fee
three ways: a fixed share for the platform, the creator's share chosen at launch (up to 70% of the fee), and the
rest credited to the launch's own locker. After graduation the locker adds that balance to the pool as one-sided
bids below the market price, placed from the pool's own time-weighted price. No position in these pools can
have liquidity removed. `FeeLiquidityLaunchFactory` and `FeeLiquidityClaimsLaunchFactory` create these markets;
the second holds a launch's reserved supply in the pool manager as ERC-6909 claims of its locker.

Every create on `EtherLaunchFactory` and the fee-liquidity factories also has a salted form. The token is
deployed with CREATE2 under a salt whose high 160 bits are the caller's address, so a salt mined for one wallet
gives every other wallet a different address. `tokenInitCodeHash` returns the hash a salt is mined against.

A combined launch adds `Collection721`, or `EtherCollection` on an ETH market, and `AllocationVesting`. A
share of every mint routes into the token's market, capped at what the market still needs, and each mint
records a claim on a share of the supply reserved for minters, released after a cliff.

## Wake

`AgentPayeeFactory` makes one payee per NFT, at an address it answers before the payee exists. A market whose
creator fee recipient is moved to that payee pays its creator income to whoever holds the NFT when a payout
runs, and anyone can run one. `WakeSplitFactory` does the same for up to 256 pieces at once, each paid its
weight's share. Neither factory nor anything they create has an owner or a setting.

## Guardrails

Fixed at creation and immutable for the life of a market: the settlement asset, the funding target, the trade
fee, the creator's own charge, the creator's share of the fee, and the hook. No owner call reaches a market that
already exists.

Bounded on chain: the trade fee and the creator's own charge at 10% each and 20% together, checked in both the
factory and the hook; the launch fee; the royalty at 10%; and the seed price band a launch must open inside.
The liquidity lock is permanent when a launch declares it so, refused independently by the locker and the
hook. Ownership is two-step throughout and `renounceOwnership` is disabled.

For the first three seconds of a launch a non-exempt buyer pays an opening tax that starts near the whole
trade and falls linearly to zero. It buys no tokens.

## Build

```
forge install
forge build
```

`foundry.toml` pins the compiler and carries the profiles the deployed contracts were built with; each
contract's explorer page shows its own settings. `forge install` fetches forge-std and OpenZeppelin at the
commits `foundry.lock` pins. The Uniswap and LayerZero sources are vendored under `lib/`, and
`lib/v4-core/PROVENANCE.md` records which Uniswap commit the vendored files came from and how to re-verify
them.

Tests are not in this repository yet.

## Security

Report a suspected vulnerability privately to security@ripples.run before disclosing it anywhere
public. The organization's [security policy](https://github.com/ripples-dot-run/.github/blob/main/SECURITY.md)
has the detail.

## Licence

Ripples' contracts are MIT; see `LICENSE`. The two draft ERC interfaces copied from their authors'
repositories, `src/credit/IRepayFirstPayee.sol` and `src/standards/interfaces/ILiquidityLocks.sol`, are
CC0-1.0. Vendored dependencies keep their upstream terms, which are not all MIT. `lib/v4-core/PROVENANCE.md`
names the six Uniswap files that are BUSL-1.1 and the one Ripples library that compiles one of them in.
`lib/layerzero` carries LayerZero's sources under their own MIT and LZBL-1.2 licences, pinned in
`lib/layerzero/sources.json`.
