# Ripples contracts

Solidity source for the Ripples launchpad on Robinhood Chain, Base, Ethereum and Arc. A launch creates a
fixed-supply token with a market built into it, and it can carry an NFT collection tied to that market. A
market can also pay its creator income to whoever holds an NFT, and the income follows that NFT from holder
to holder.

Ripples runs on Solana as well. That program is not in this repository.

## Deployed

Verify deployed bytecode against the verified sources before trusting an address. This tree is the source as
it stands today; a contract deployed earlier was compiled from the source as it stood on its deploy date. The
full record, read live from the chain, is at [ripples.run/docs#proof](https://ripples.run/docs#proof).

### Robinhood Chain, chain 4663

Ownership of these contracts is held by a Safe. A Uniswap v4 pool's hook is part of its key, so every market stays on the hook it launched with: $RIPPLES and $KOI on the launch hook for good, and every market since on a quote-fee hook.

Markets settled in ETH, from 2 October 2026. New launches are created here.

| | |
| --- | --- |
| Token launch factory | [`0xb5B8179F6a881c67d938f66Fa767A08421d7AAB9`](https://robinhoodchain.blockscout.com/address/0xb5B8179F6a881c67d938f66Fa767A08421d7AAB9) |
| Founders Window token launch factory | [`0x085c4932d0A5e1B2D86318738427928e9D574a05`](https://robinhoodchain.blockscout.com/address/0x085c4932d0A5e1B2D86318738427928e9D574a05) |
| Token launch factory, first ETH pair | [`0xF7653D220Ea47d17b88A99CbEB112cAfF2B335e7`](https://robinhoodchain.blockscout.com/address/0xF7653D220Ea47d17b88A99CbEB112cAfF2B335e7) |
| Founders Window factory, first ETH pair | [`0x0b8fDb549E2e5881997Ac98293AC0429393E9151`](https://robinhoodchain.blockscout.com/address/0x0b8fDb549E2e5881997Ac98293AC0429393E9151) |
| Hook | [`0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC`](https://robinhoodchain.blockscout.com/address/0x6172fD469E900F74eD04b1763daB4D2c2BFB6AcC) |
| Quote registry | [`0x06204B55AD0f2BEcC132a81Ab74924FEf3B2f1b9`](https://robinhoodchain.blockscout.com/address/0x06204B55AD0f2BEcC132a81Ab74924FEf3B2f1b9) |
| Fee router (70% buyback, 30% treasury) | [`0x52Eb066A860bd413924D57aE06f4e2824DeC443a`](https://robinhoodchain.blockscout.com/address/0x52Eb066A860bd413924D57aE06f4e2824DeC443a) |
| Founders Window fee router (all to the buyback) | [`0x86418E3C5794cE2D6a7bF52f996De45c96368Be2`](https://robinhoodchain.blockscout.com/address/0x86418E3C5794cE2D6a7bF52f996De45c96368Be2) |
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
| Quote-fee router (70% buyback, 30% treasury) | [`0xC8842e8196E96Cef0988Cffb144722fDe8a8a684`](https://robinhoodchain.blockscout.com/address/0xC8842e8196E96Cef0988Cffb144722fDe8a8a684) |
| Founders Window router (all to the buyback) | [`0x8d8DcC0024B178cccDA2602654d2F269998dBB9e`](https://robinhoodchain.blockscout.com/address/0x8d8DcC0024B178cccDA2602654d2F269998dBB9e) |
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

Fees and the burn.

| | |
| --- | --- |
| Buyback burner | [`0xA206C88C69C241A8BdF02636b890E7573bFfC20f`](https://robinhoodchain.blockscout.com/address/0xA206C88C69C241A8BdF02636b890E7573bFfC20f) |
| Buyback venue | [`0x804D0569de5e273dE63e940B03C5630cAe1390D2`](https://robinhoodchain.blockscout.com/address/0x804D0569de5e273dE63e940B03C5630cAe1390D2) |
| Burn router (creator leg of $RIPPLES and $KOI) | [`0x762c3A161965B9a8bb190c28d5FC7AFa7631D697`](https://robinhoodchain.blockscout.com/address/0x762c3A161965B9a8bb190c28d5FC7AFa7631D697) |
| Ops router (treasury of the launch hook's factories) | [`0xD07b32BECEaee0e23E88F892e81ee76CF9bED48E`](https://robinhoodchain.blockscout.com/address/0xD07b32BECEaee0e23E88F892e81ee76CF9bED48E) |

Holders, agents and Wake.

| | |
| --- | --- |
| Holder share factory | [`0x48eBd2b9d44663BfbBd5eD869ac577e802F75B7d`](https://robinhoodchain.blockscout.com/address/0x48eBd2b9d44663BfbBd5eD869ac577e802F75B7d) |
| Holder rewards factory (launch hook) | [`0x1CF47470213C2b22d1e72aD24aA977342FB85178`](https://robinhoodchain.blockscout.com/address/0x1CF47470213C2b22d1e72aD24aA977342FB85178) |
| Agent treasury factory, Founders Window | [`0xB0E1C67b9efA60AeF3DC344eF3291dc93e313Afa`](https://robinhoodchain.blockscout.com/address/0xB0E1C67b9efA60AeF3DC344eF3291dc93e313Afa) |
| Agent treasury factory | [`0xE7E2B4c0E5040C4740DF1217D7cbfE5A0586948D`](https://robinhoodchain.blockscout.com/address/0xE7E2B4c0E5040C4740DF1217D7cbfE5A0586948D) |
| Wake factory (AgentPayeeFactory) | [`0xf39cF6913cB357157b6785BFE913f63cb720fAC6`](https://robinhoodchain.blockscout.com/address/0xf39cF6913cB357157b6785BFE913f63cb720fAC6) |
| Shared wake factory (WakeSplitFactory) | [`0xa19D01D2F72c0981Cd73755a8Fb60B33B1837090`](https://robinhoodchain.blockscout.com/address/0xa19D01D2F72c0981Cd73755a8Fb60B33B1837090) |
| Stock link registry | [`0x471e818eF4bE09495593aaDC62c218E0D035fC34`](https://robinhoodchain.blockscout.com/address/0x471e818eF4bE09495593aaDC62c218E0D035fC34) |

Bridged Crosscurrents. A bridged token moves through the release that made it, so the earlier releases stay listed.

| | |
| --- | --- |
| Registrar | [`0xc88FB0F529F45612614f1FA26Da1B74e861E12Db`](https://robinhoodchain.blockscout.com/address/0xc88FB0F529F45612614f1FA26Da1B74e861E12Db) |
| Coordinator | [`0x5da1e60ad67842Bdb020D795fD9a12A0a6C9782D`](https://robinhoodchain.blockscout.com/address/0x5da1e60ad67842Bdb020D795fD9a12A0a6C9782D) |
| Market factory | [`0x00c36776E5D3e9d0a825521C8e7231c5E10450b3`](https://robinhoodchain.blockscout.com/address/0x00c36776E5D3e9d0a825521C8e7231c5E10450b3) |
| Registrar, earlier release | [`0x50119139f366E1932EAc0c0d955E5b69979EC4d7`](https://robinhoodchain.blockscout.com/address/0x50119139f366E1932EAc0c0d955E5b69979EC4d7) |
| Coordinator, earlier release | [`0xb9F2554Df52928Db76C475BE25c993733900De7c`](https://robinhoodchain.blockscout.com/address/0xb9F2554Df52928Db76C475BE25c993733900De7c) |
| Market factory, earlier release | [`0xF64d6f50f884eFeC402063cEDd648A8E70fb50Df`](https://robinhoodchain.blockscout.com/address/0xF64d6f50f884eFeC402063cEDd648A8E70fb50Df) |
| Registrar, first release | [`0xD7951a0311807Ebcf5488F2D0c1fbd99A672Ded7`](https://robinhoodchain.blockscout.com/address/0xD7951a0311807Ebcf5488F2D0c1fbd99A672Ded7) |
| Coordinator, first release | [`0x3c3087da50ba7a61716F97E05796FBfD7690d8eB`](https://robinhoodchain.blockscout.com/address/0x3c3087da50ba7a61716F97E05796FBfD7690d8eB) |
| Market factory, first release | [`0xbd3AE5229bbB346DDB113930A925bb73A4E2762d`](https://robinhoodchain.blockscout.com/address/0xbd3AE5229bbB346DDB113930A925bb73A4E2762d) |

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
| Buyback | [`0x2a3f24c4426f341E55655992b5d9Dd62e249F23B`](https://basescan.org/address/0x2a3f24c4426f341E55655992b5d9Dd62e249F23B) |
| Holder share factory | [`0xa39dcd9905765F1a85bFe45A9278E98b04Ee6f3a`](https://basescan.org/address/0xa39dcd9905765F1a85bFe45A9278E98b04Ee6f3a) |
| Holder rewards factory | [`0x5B77FDFFa46e487a74747A8990853E96E130F0e3`](https://basescan.org/address/0x5B77FDFFa46e487a74747A8990853E96E130F0e3) |
| Wake factory (AgentPayeeFactory) | [`0x9478B94B71Df9ACF0d300D782144C720528aC086`](https://basescan.org/address/0x9478B94B71Df9ACF0d300D782144C720528aC086) |
| Shared wake factory (WakeSplitFactory) | [`0xe1F25174e20FAe6351cF1341E076D0cbb4dbbBf8`](https://basescan.org/address/0xe1F25174e20FAe6351cF1341E076D0cbb4dbbBf8) |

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
| Buyback | [`0x2a3f24c4426f341E55655992b5d9Dd62e249F23B`](https://etherscan.io/address/0x2a3f24c4426f341E55655992b5d9Dd62e249F23B) |
| Holder share factory | [`0xcC91Eb9e5082D8C2002F203F71C82cdE6f54bcfc`](https://etherscan.io/address/0xcC91Eb9e5082D8C2002F203F71C82cdE6f54bcfc) |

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
| Crosscurrent fill factory | [`0xc3Cf8fB9618FCf66D8066be4B64fe80f7B2042Aa`](https://explorer.arc.io/address/0xc3Cf8fB9618FCf66D8066be4B64fe80f7B2042Aa) |
| Crosscurrent fill factory, token and collection | [`0x34A217F5642e66566ba6e1d89D521044f20c7AC4`](https://explorer.arc.io/address/0x34A217F5642e66566ba6e1d89D521044f20c7AC4) |
| Crosscurrent agent factory | [`0x23823e042943270fC4EAE30CBeB46EEcbb80767a`](https://explorer.arc.io/address/0x23823e042943270fC4EAE30CBeB46EEcbb80767a) |
| Holder rewards factory | [`0xe5853090DA48bE24e43CE7cB9A132abd66A854f3`](https://explorer.arc.io/address/0xe5853090DA48bE24e43CE7cB9A132abd66A854f3) |
| Bridged Crosscurrent registrar | [`0x2d7CcA83775a6166130C98EBCaFC958CAa72b4eD`](https://explorer.arc.io/address/0x2d7CcA83775a6166130C98EBCaFC958CAa72b4eD) |
| Bridged Crosscurrent coordinator | [`0xea09a18EEf32C45566b976E562cc598E22a078e2`](https://explorer.arc.io/address/0xea09a18EEf32C45566b976E562cc598E22a078e2) |
| Bridged Crosscurrent market factory | [`0x009a36f629619096dBF4EF47ec2d9c04e3a7Bd7f`](https://explorer.arc.io/address/0x009a36f629619096dBF4EF47ec2d9c04e3a7Bd7f) |
| Bridged Crosscurrent registrar, earlier release | [`0x3dE1A4b2A92A517091064DB1dE74857608aB41D3`](https://explorer.arc.io/address/0x3dE1A4b2A92A517091064DB1dE74857608aB41D3) |
| Bridged Crosscurrent coordinator, earlier release | [`0xB0EB026268CCb9082De27c1BD8D55a8aEc2a40c5`](https://explorer.arc.io/address/0xB0EB026268CCb9082De27c1BD8D55a8aEc2a40c5) |
| Bridged Crosscurrent market factory, earlier release | [`0x130A35F35924cdB6AF44f6B7f9e0b4734bDDb66A`](https://explorer.arc.io/address/0x130A35F35924cdB6AF44f6B7f9e0b4734bDDb66A) |
| Bridged Crosscurrent registrar, first release | [`0x64174975C9c2Cb7908D1D6deC958061BCF0282C1`](https://explorer.arc.io/address/0x64174975C9c2Cb7908D1D6deC958061BCF0282C1) |
| Bridged Crosscurrent coordinator, first release | [`0xe399dd4823Ad9E23d96EB3CC8BDD662932F9D8E1`](https://explorer.arc.io/address/0xe399dd4823Ad9E23d96EB3CC8BDD662932F9D8E1) |
| Bridged Crosscurrent market factory, first release | [`0x8f953B865a5a604e9A7Dbbea0cD8DA5f5416fd97`](https://explorer.arc.io/address/0x8f953B865a5a604e9A7Dbbea0cD8DA5f5416fd97) |

## How a launch works

A launch is a Uniswap v4 pool from its first trade. The hook every market trades through prices the curve,
charges the trade fee, and keeps the ledger each party is paid from: `LaunchHook` for the first markets, and
`QuoteFeeHook` for every market since, which takes its fee from the quote side of each swap. A factory
validates a launch and checks the arithmetic of its supply before anything is deployed: `TokenLaunchFactory`,
`QuoteFeeFactory`, or `EtherLaunchFactory` for a market settled in its chain's own ETH, which takes the launch
fee and any opening buy as the value of the create itself. `LPLocker`, or `EtherLocker` on an ETH market, holds
the pool position and settles graduation, when the raise and the reserved supply move into the permanent
position and lock.

Every create on `EtherLaunchFactory` also has a salted form. The token is deployed with CREATE2 under a salt
whose high 160 bits are the caller's address, so a salt mined for one wallet gives every other wallet a
different address. `tokenInitCodeHash` returns the hash a salt is mined against.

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
fee, the creator's own charge, and the hook. No owner call reaches a market that already exists.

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
forge test
```

`foundry.toml` pins the compiler. `forge install` fetches forge-std and OpenZeppelin; the Uniswap and
LayerZero sources are vendored under `lib/`. `lib/v4-core/PROVENANCE.md` records which Uniswap commit the
vendored files came from and how to re-verify them.

Tests are not in this repository yet.

## Security

Report a suspected vulnerability privately to security@ripples.run before disclosing it anywhere
public. The organization's [security policy](https://github.com/ripples-dot-run/.github/blob/main/SECURITY.md)
has the detail.

## Licence

Ripples' contracts are MIT; see `LICENSE`. Vendored dependencies keep their upstream terms, which
are not all MIT. `lib/v4-core/PROVENANCE.md` names the six Uniswap files that are BUSL-1.1 and the
one Ripples library that compiles one of them in. `lib/layerzero` carries LayerZero's sources under their own
MIT and LZBL-1.2 licences, pinned in `lib/layerzero/sources.json`.
