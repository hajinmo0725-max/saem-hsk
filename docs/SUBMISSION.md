# Submission material

Text for the DoraHacks BUIDL page and a short Korean pitch. Replace `<VAULT_ADDRESS>` and
`<LIVE_NUMBERS>` once the vault is on mainnet.

## BUIDL page (English)

**Name:** Saem (샘)

**Track:** AI Agent Trading

**One line:** An agent that quotes liquidity on HSKSwap instead of taking it, inside limits it cannot override, with an honest measurement of what that earns.

**The problem**

Trading agents on a DEX are takers. Each swap pays the pool fee, 0.3% here, and a round trip costs
0.6% before the price has moved at all. On a thin market that fee is most of what an agent loses.

**What Saem does**

It takes the other side. The agent keeps one concentrated-liquidity range on the WHSK/USDT pool and
is paid the fee. Each cycle it estimates a fair price from the pool's TWAP and a reference venue,
sets a width from recent movement, and moves the range when the market leaves it.

`RangeVault.sol` holds the funds and bounds the agent on-chain: one range at a time with bounded
width, placed near the TWAP; no adding liquidity or swapping when spot has been pushed away from
the TWAP; caps on deployed value and on each rebalancing swap under an immutable ceiling; a daily
loss limit; a stop price anyone can trigger. Closing the range always works. The agent key can
never withdraw.

**What we measured**

We replayed every swap of the pool over 41.5 days against a 50 USDT position run by the agent's
rules. The price fell about 16% in that period.

- The position earned 1.14 USDT of fees, 2.3% of capital in six weeks.
- It ended at 46.94 USDT against 47.44 for simply holding the same inventory.
- The reason is in the data: one address makes 95% of the pool's swaps and trades when the pool is mispriced against a reference venue. A liquidity provider is that trader's counterparty.

So on this pool today the maker side is not profitable either. We report that rather than a
favourable slice. What the project contributes is the vault, the agent, and the measurement.

**On mainnet**

Vault: `<VAULT_ADDRESS>` on HSK Chain (chain ID 177), using HSKSwap's position manager and
SwapRouter02. Record so far: `<LIVE_NUMBERS>`.

**How it is built**

- 26 Foundry tests against unmodified Uniswap V3 bytecode, an end-to-end run of the agent on a local chain, and a fork test against the real HSKSwap pool and position manager. All run in CI.
- The agent is standard-library Python plus Foundry's `cast` for signing, run from GitHub Actions every 20 minutes.
- The dashboard's chat box answers in Korean and English from the published record and turns change requests into a transaction for the owner's wallet.

**Limits we know about**

- Not audited. Balances are kept small.
- A compromised agent key can lose up to the daily loss limit per day through repeated rebalancing swaps until the owner pauses the vault.
- Gas is not included in the backtest. Frequent range moves would cost more than they earn at this size.

**Links:** repository `https://github.com/hajinmo0725-max/saem-hsk`, dashboard `https://hajinmo0725-max.github.io/saem-hsk/`

## 데모데이 발표 (한국어, 약 2분)

1. DEX에서 거래하는 에이전트는 스왑할 때마다 수수료를 냅니다. 이 풀에서는 한 번에 0.3%이고 왕복하면 0.6%입니다. 거래량이 적은 시장에서는 이 수수료가 손실의 대부분입니다.
2. Saem은 반대편에 섭니다. 에이전트는 WHSK/USDT 풀에 집중 유동성 구간을 하나 유지하고 수수료를 받습니다. 구간의 중심은 풀의 TWAP과 참조 거래소 가격으로 정하고, 폭은 최근 가격 변동으로 정합니다.
3. 자금은 금고 컨트랙트가 보관합니다. 에이전트는 구간을 열고 닫고 재고를 맞추는 일만 할 수 있고, 폭과 위치와 금액과 하루 손실이 컨트랙트에서 제한됩니다. 에이전트 키로는 출금할 수 없습니다.
4. 저희는 풀의 41.5일 스왑 기록 전체를 이 규칙으로 재생했습니다. 50 USDT로 수수료 1.14 USDT를 벌었지만 같은 재고를 그대로 들고 있던 경우보다 0.5 USDT 적게 남았습니다.
5. 원인도 데이터에 있습니다. 이 풀 스왑의 95%를 주소 하나가 만들고, 그 주소는 풀 가격이 참조 가격과 벌어졌을 때 거래합니다. 유동성 공급자는 그 주소의 상대방입니다.
6. 그래서 저희는 이 전략이 지금 이 풀에서 수익을 낸다고 말하지 않습니다. 저희가 내놓는 것은 에이전트가 넘을 수 없는 한도를 가진 금고와, 결과를 있는 그대로 재는 방법입니다.
