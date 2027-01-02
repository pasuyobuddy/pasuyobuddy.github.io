---
name: mt5-trendrider-ea
description: Use when building, changing, reviewing or testing a MetaTrader 5 Expert Advisor (MQL5) for this owner - TrendRider EA, EURUSD M15 trend strategy, risk per trade, 1:2 reward-to-risk, adding filters like ADX or pullback entries, compiling, backtesting in Strategy Tester, or explaining why an EA won at first and then lost.
---

# MT5 TrendRider EA

`experts/TrendRiderEA.mq5` is the owner's EA. It has **never been compiled or backtested** (no MetaEditor in the cloud container). Always say so when handing over changes.

## Owner's settings (defaults in the file)

| Setting | Value |
|---|---|
| Symbol / timeframe | EURUSD, M15 (`InpTF = PERIOD_M15`) |
| Risk | **0.5% of balance per trade.** The owner wrote "risk. 5℅", read as 0.5%; if they mean 5%, warn that five losses in a row lose about 23% |
| Stop / target | SL = 1.5 × ATR(14); TP = SL × `InpRR` (2.0 = 1:2) |
| Management | Breakeven at 1R (+10 pts), trailing **off** (keeps the full 1:2 target) |
| Filters | Max spread 20 pts, session 07–20 broker time, 1 position, 3% daily loss stop, free-margin check |
| Entry | EMA20 crosses EMA50 on a **closed** bar, close beyond EMA200, RSI(14) above/below 50; close on opposite signal |

## Code conventions to keep

- Indicator handles created once in `OnInit`, released in `OnDeinit`; read values with `GetBuffer(handle, shift)` at shift ≥ 1 (closed bars only).
- Signals once per new bar (`iTime` check); trade management on every tick.
- Lot size from risk money ÷ (SL distance / tick size × tick value, using `SYMBOL_TRADE_TICK_VALUE_LOSS`), floored to the volume step. **If below the broker minimum, skip the trade, never round up.**
- Respect `SYMBOL_TRADE_STOPS_LEVEL` for SL/TP and trailing, and use `CTrade` with `SetTypeFillingBySymbol`.
- Every new feature is an `input` with a sensible default, and off-by-default when it changes the strategy's behaviour.

## Strategy advice that fits this owner

The owner had a pullback EA that "won at first, then lost". Explain the usual causes before adding features: regime change (trend → range), over-fitting, hidden-risk money management (martingale, grid, no SL), costs on M15, too few trades. Recommended next improvement: a regime filter (ADX > 20–25, or the H1 trend agreeing). Never add martingale, grid or averaging down.

## Testing (needs the owner's Windows laptop)

The cloud can't run MT5. To compile and backtest, the owner shares the MT5 data folder through the Claude desktop app (Settings → Claude Code → Remote Control), then `list_computer_folders` → `request_computer_folder`. Then:

- Compile: `metaeditor64.exe /compile:"MQL5\Experts\TrendRiderEA.mq5" /log`, read the `.log` and fix until 0 errors.
- Backtest: write a `tester.ini` (Expert, Symbol=EURUSD, Period=M15, Model=4 real ticks, dates, Deposit, Report, ReplaceReport=1, ShutdownTerminal=1) and run `terminal64.exe /config:tester.ini` with MT5 closed.
- Tune on **2021–2023**, judge on **2024–2025** (out of sample). Keep a change only if it helps both and there are 200+ trades. Report profit factor, max drawdown %, trades, win rate (at 1:2 the break-even win rate is about 34%).
- Strategy Tester and demo accounts only. Never place live trades, change account settings or handle login details.

## Hand-over format

Short Taglish/English summary: what the EA now does, the inputs that changed, how to install (Data Folder → MQL5/Experts → compile F7), "backtest with real ticks before going live, demo first", and that no EA guarantees profit.
