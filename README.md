# XScanner (MT5 multi-pair pullback scanner)

A MetaTrader 5 Expert Advisor that scans many forex and crypto pairs on closed M1 candles, using pullback
rules based on market structure, and takes the best-ranked setup. **One trade at a time** across all pairs.
Runs on Kali Linux under Wine.

## What it does

- Scans every symbol in `InpSymbols`. Gold (XAU) symbols are skipped in code.
  USDCADm, NZDUSDm, USDCHFm, ETHUSDm, LTCUSDm, XRPUSDm).
- Arms a setup when price pulls back into the zone and turns; ignores spike candles and moves that are too small.
- Ranks setups by a score (0 to 1) from the turn candle's strength and the size of the impulse. `InpMinScore` is the minimum.
- Risk: `InpRiskPct` of balance per trade. A setup is skipped if the smallest lot would risk more than that.
- Exits: breakeven, then TP1, then TP2 stop moves; TP3 at `InpTP3R` R on the broker's server.
- Daily target: `InpDailyTargetPct` of the start-of-day balance, counted on this EA's trades only.
- The score is built in, not tested on history. Ranking by backtest results is not done yet.
- No cap on open trades: each one risks InpRiskPct, so several open at once can add up. Not done yet: news filter, tick-flow confirmation.

## Install

```
./scripts/install.sh          # copies XScanner into every MT5 install and tries to compile it
```

Then in MetaEditor (F4), press F7 on `Experts/XScanner.mq5` if the script says it wasn't compiled.

Attach **XScanner to ONE chart per account** (any symbol). Turn on Algo Trading. Do not attach it to a second chart
on the same account, and do not run two copies of it on one account at the same time.

## On-chart panel

The panel sits on the chart: the EA version and open-trade count, the day P/L against the target, and one line
per pair (direction and the reason it is waiting, or that it is trading).

## Status file and local dashboard

XScanner writes `XScanner_status.json` into its terminal's `MQL5/Files` folder every second. The dashboard reads it:

```
python3 dashboard/server.py --status "/path/to/MQL5/Files/XScanner_status.json"
```

Open http://127.0.0.1:8765 in a browser on the same machine. It listens on 127.0.0.1 only and never handles broker logins.

## Several accounts

One MT5 terminal can be logged into one account at a time.

```
./scripts/add-account.sh 2     # creates a portable copy in C:\MT5\Acc2 and opens it so you can log in
./scripts/add-account.sh --list
./scripts/start.sh             # starts every terminal that is not running
./scripts/stop.sh              # stops the watchdog and closes all terminals
```

Each account terminal needs its own XScanner attached to one chart.

## Startup

`./scripts/install-autostart.sh` runs `scripts/autostart.sh` at login. It waits for the internet, starts every
terminal, and restarts any that close. Log: `autostart.log`. Remove with `./scripts/install-autostart.sh --remove`.

## Repository layout

- `src/XScanner.mq5`: the EA.
- `dashboard/`: local status page and its server.
- `scripts/`: install, account and startup scripts.
- `rust/scalper-core/`: pure trading math (level, stop and target calculations) with tests. Not connected to the EA yet.

## Setup strategies (input `InpStrategy`)

- `0` pullback (default): pullback to `InpPullbackPct` of the impulse, then a turn candle.
- `1` deep pullback: same, but the pullback must reach `InpDeepPct` (61.8 by default).
- `2` breakout retest: a fresh break of structure, a return to the broken level, then a turn candle.

Strategies 1 and 2 have not been tested. Compare them on demo, or in the Strategy Tester on one symbol, before
using them. Each trade's comment carries its strategy (`S0`, `S1`, `S2`).

## Stop width (inputs `InpStopBufferCandles`, `InpStopFloorPct`)

The stop sits beyond the pullback extreme by the larger of `InpStopBufferCandles` average candles (plus spread)
and `InpStopFloorPct` of price. The default was 0.5 candles and 0.02%, which put stops very close on M1.
The default is now 1.5 candles. Test it: a wider stop means a bigger loss per trade, so the lot size shrinks
automatically to keep `InpRiskPct`. `InpMaxStopPct` (0.80%) still skips setups whose stop is too wide.
