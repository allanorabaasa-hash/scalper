//! Trading math for XAUScalper. These functions mirror the MQL5 logic in
//! `src/XAUScalper.mq5` (v19.40). They are pure: no I/O, no broker calls, so they can be
//! tested here. The EA does not call this crate yet (there is no Rust <-> MT5 bridge).

/// Trade direction: +1 for buy, -1 for sell (the same sign convention as the EA's `dir`).
pub type Dir = i8;

/// Daily target in account currency: starting balance x percent / 100.
/// The target is fixed for the whole day; the caller passes the day's starting balance.
pub fn daily_target(start_balance: f64, pct: f64) -> f64 {
    start_balance * pct / 100.0
}

/// True once the bot's day P&L (closed + open) reaches the daily target.
/// A target of 0 or no starting balance means the target is off.
pub fn target_reached(start_balance: f64, day_pl: f64, pct: f64) -> bool {
    pct > 0.0 && start_balance > 0.0 && day_pl >= daily_target(start_balance, pct)
}

/// Breakeven trigger in R (InpBreakevenR), TP1 and TP2 in R (InpTP1R, InpTP2R), TP3 = 3R.
pub const BREAKEVEN_R: f64 = 0.5;
pub const TP1_R: f64 = 0.7;
pub const TP2_R: f64 = 2.0;
pub const TP3_R: f64 = 3.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Levels {
    pub entry: f64,
    pub risk: f64,
    pub breakeven: f64,
    pub tp1: f64,
    pub tp2: f64,
    pub tp3: f64,
}

/// Levels for a trade with entry, initial stop and direction. `None` when the stop is on the
/// wrong side of the entry (invalid risk), in which case no trade may be opened.
pub fn levels(entry: f64, stop: f64, dir: Dir) -> Option<Levels> {
    let d = dir as f64;
    let risk = d * (entry - stop);
    if risk <= 0.0 || !risk.is_finite() {
        return None;
    }
    Some(Levels {
        entry,
        risk,
        breakeven: entry + d * BREAKEVEN_R * risk,
        tp1: entry + d * TP1_R * risk,
        tp2: entry + d * TP2_R * risk,
        tp3: entry + d * TP3_R * risk,
    })
}

/// Breakeven stop: the entry moved by the spread cost, so a breakeven exit covers it.
pub fn breakeven_stop(entry: f64, spread: f64, dir: Dir) -> f64 {
    entry + dir as f64 * spread
}

/// A stop may only move in the trade's favour. `cur <= 0` means no stop is set yet.
pub fn stop_improves(dir: Dir, want: f64, cur: f64, tick: f64) -> bool {
    if cur <= 0.0 {
        return true;
    }
    if dir > 0 {
        want > cur + tick
    } else {
        want < cur - tick
    }
}

/// What the smart-exit state machine does on a tick. Mirrors ManageSmartExit():
/// stage 0 = initial stop, 1 = breakeven set, 2 = stops at TP1, 3 = stops at TP2.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Transition {
    Wait,
    /// Move every remaining stop to `sl`, then the stage becomes `to`.
    MoveStops { to: u8, sl: f64 },
    /// Price is already back past the new stop level: close the remaining positions at market.
    CloseAll { to: u8 },
}

/// `best` is the best price since the batch opened (candles + live price); `px` the current
/// price on the side that closes the trade (bid for buy, ask for sell).
pub fn next_transition(stage: u8, dir: Dir, best: f64, px: f64, spread: f64, lv: &Levels) -> Transition {
    let d = dir as f64;
    let be_stop = breakeven_stop(lv.entry, spread, dir);
    if stage < 1 && d * (best - lv.breakeven) >= 0.0 {
        return if d * (px - be_stop) <= 0.0 {
            Transition::CloseAll { to: 1 }
        } else {
            Transition::MoveStops { to: 1, sl: be_stop }
        };
    }
    if stage == 1 && d * (best - lv.tp1) >= 0.0 {
        return if d * (px - lv.tp1) <= 0.0 {
            Transition::CloseAll { to: 2 }
        } else {
            Transition::MoveStops { to: 2, sl: lv.tp1 }
        };
    }
    if stage == 2 && d * (best - lv.tp2) >= 0.0 {
        return if d * (px - lv.tp2) <= 0.0 {
            Transition::CloseAll { to: 3 }
        } else {
            Transition::MoveStops { to: 3, sl: lv.tp2 }
        };
    }
    Transition::Wait
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: f64, b: f64) -> bool {
        (a - b).abs() < 1e-9
    }

    #[test]
    fn daily_target_is_ten_percent_of_start_balance_for_each_test_balance() {
        for (bal, want) in [(25.0, 2.5), (50.0, 5.0), (100.0, 10.0), (500.0, 50.0), (1000.0, 100.0), (5000.0, 500.0)] {
            assert!(close(daily_target(bal, 10.0), want), "balance {bal}");
        }
    }

    #[test]
    fn target_reached_only_at_or_above_target_and_when_on() {
        assert!(!target_reached(1000.0, 99.99, 10.0));
        assert!(target_reached(1000.0, 100.0, 10.0));
        assert!(!target_reached(1000.0, 500.0, 0.0), "0% means off");
        assert!(!target_reached(0.0, 500.0, 10.0), "no starting balance means off");
    }

    #[test]
    fn levels_for_buy_are_one_to_three() {
        let lv = levels(2000.0, 1990.0, 1).unwrap();
        assert!(close(lv.risk, 10.0));
        assert!(close(lv.breakeven, 2005.0));
        assert!(close(lv.tp1, 2007.0));
        assert!(close(lv.tp2, 2020.0));
        assert!(close(lv.tp3, 2030.0));
        assert!(close(lv.tp3 - lv.entry, 3.0 * lv.risk), "TP3 is 3R");
    }

    #[test]
    fn levels_for_sell_mirror_buy() {
        let lv = levels(2000.0, 2010.0, -1).unwrap();
        assert!(close(lv.tp1, 1993.0));
        assert!(close(lv.tp3, 1970.0));
        assert!(close(lv.breakeven, 1995.0));
    }

    #[test]
    fn invalid_stop_side_gives_no_levels() {
        assert!(levels(2000.0, 2010.0, 1).is_none(), "buy with stop above entry");
        assert!(levels(2000.0, 2000.0, 1).is_none(), "zero risk");
        assert!(levels(2000.0, 1990.0, -1).is_none(), "sell with stop below entry");
    }

    #[test]
    fn breakeven_stop_includes_spread() {
        assert!(close(breakeven_stop(2000.0, 0.3, 1), 2000.3));
        assert!(close(breakeven_stop(2000.0, 0.3, -1), 1999.7));
    }

    #[test]
    fn stops_never_move_backwards() {
        assert!(stop_improves(1, 2001.0, 2000.0, 0.01));
        assert!(!stop_improves(1, 1999.0, 2000.0, 0.01), "buy: lower stop is backwards");
        assert!(!stop_improves(1, 2000.005, 2000.0, 0.01), "within one tick is a no-op");
        assert!(stop_improves(-1, 1999.0, 2000.0, 0.01));
        assert!(!stop_improves(-1, 2001.0, 2000.0, 0.01));
        assert!(stop_improves(1, 1990.0, 0.0, 0.01), "no stop set yet");
    }

    #[test]
    fn full_buy_progression_breakeven_then_tp1_then_tp2() {
        let lv = levels(2000.0, 1990.0, 1).unwrap();
        let spread = 0.3;
        // price reaches breakeven trigger 2005 -> stops to entry + spread
        assert_eq!(next_transition(0, 1, 2005.5, 2005.2, spread, &lv), Transition::MoveStops { to: 1, sl: 2000.3 });
        // stage 1, price reaches TP1 2007 -> stops to TP1
        assert_eq!(next_transition(1, 1, 2007.2, 2007.1, spread, &lv), Transition::MoveStops { to: 2, sl: 2007.0 });
        // stage 2, price reaches TP2 2020 -> stops to TP2
        assert_eq!(next_transition(2, 1, 2020.1, 2020.1, spread, &lv), Transition::MoveStops { to: 3, sl: 2020.0 });
        // nothing to do while price is between triggers
        assert_eq!(next_transition(1, 1, 2006.0, 2006.0, spread, &lv), Transition::Wait);
    }

    #[test]
    fn missed_touch_closes_at_market_instead_of_moving_stop_behind_price() {
        let lv = levels(2000.0, 1990.0, 1).unwrap();
        // breakeven touched while offline, price already back below entry + spread
        assert_eq!(next_transition(0, 1, 2006.0, 2000.1, 0.3, &lv), Transition::CloseAll { to: 1 });
        // TP1 touched but price back below TP1
        assert_eq!(next_transition(1, 1, 2008.0, 2006.5, 0.3, &lv), Transition::CloseAll { to: 2 });
    }

    #[test]
    fn sell_progression_mirrors_buy() {
        let lv = levels(2000.0, 2010.0, -1).unwrap();
        let spread = 0.3;
        assert_eq!(next_transition(0, -1, 1994.0, 1994.2, spread, &lv), Transition::MoveStops { to: 1, sl: 1999.7 });
        assert_eq!(next_transition(1, -1, 1992.5, 1992.8, spread, &lv), Transition::MoveStops { to: 2, sl: 1993.0 });
        assert_eq!(next_transition(2, -1, 1979.0, 1979.9, spread, &lv), Transition::MoveStops { to: 3, sl: 1980.0 });
    }

    #[test]
    fn stage_is_never_skipped_backwards() {
        let lv = levels(2000.0, 1990.0, 1).unwrap();
        // stage 3 is final: no transition left
        assert_eq!(next_transition(3, 1, 2100.0, 2100.0, 0.3, &lv), Transition::Wait);
        // stage 2 does not re-run the breakeven step
        assert_eq!(next_transition(2, 1, 2006.0, 2006.0, 0.3, &lv), Transition::Wait);
    }
}
