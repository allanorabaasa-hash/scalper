//+------------------------------------------------------------------+
//| XScanner.mq5 - multi-pair pullback scanner. Every armed setup trades. |
//| Attach ONE copy to ONE chart. It scans every symbol in InpSymbols |
//| on closed candles and takes the best-ranked pullback setup.       |
//+------------------------------------------------------------------+
#property copyright "Allan"
#property version   "1.02"
#property description "Scans many pairs on closed M1 candles with the XAUScalper pullback rules."
#property description "Takes every armed setup, best-ranked first. Attach to ONE chart per account."

#include <Trade\Trade.mqh>

input group "Markets"
input string          InpSymbols        = "BTCUSDm,EURUSDm,GBPUSDm,USDJPYm,AUDUSDm,USDCADm,NZDUSDm,USDCHFm,ETHUSDm,LTCUSDm,XRPUSDm";
input ENUM_TIMEFRAMES InpTF             = PERIOD_M1;
input int             InpScanSec        = 1;       // how often the EA checks for new candles and exits

input group "Structure and pullback (same rules as XAUScalper)"
input int             InpSwingBars      = 3;
input double          InpPullbackPct    = 38;
input int             InpStrategy       = 0;       // 0 = pullback, 1 = deep pullback (InpDeepPct), 2 = breakout retest
input double          InpDeepPct        = 61.8;    // strategy 1 only: how deep the pullback must reach
input int             InpEntryWindow    = 3;       // candles a setup stays armed
input int             InpMinMoveCandles = 4;
input int             InpRangeLookback  = 60;
input double          InpSpikeMult      = 4;
input int             InpSpikeCooldown  = 30;

input group "Ranking and risk"
input double          InpMinScore       = 0.5;     // 0..1 setup score needed to trade
input double          InpRiskPct        = 1.0;     // money risked per trade, % of balance
input double          InpStopBufferCandles = 1.5;  // stop sits this many average candles beyond the pullback extreme (was 0.5)
input double          InpStopFloorPct   = 0.02;  // ...but never closer than this % of price
input double          InpMinStopPct     = 0.03;    // stop distance limits, % of price
input double          InpMaxStopPct     = 0.80;
input double          InpMaxSpreadPct   = 25;      // spread at most this % of the stop

input group "Exits (take profit is TP3 on the broker's server)"
input double          InpBreakevenR     = 0.5;
input double          InpTP1R           = 0.7;
input double          InpTP2R           = 2.0;
input double          InpTP3R           = 3.0;

input group "Daily"
input double          InpDailyTargetPct = 10;      // stop new trades for the day at +this % of the day's starting balance

input group "Execution"
input int             InpMagic          = 20270101;
input int             InpSlippage       = 30;
input string          InpComment        = "XScan";

#define MAXSYM 40
#define LOOKN  400
#define PANEL_PREFIX "XS_P_"

//--- per-symbol state
string   g_sym[MAXSYM];
int      g_nsym        = 0;
datetime g_lastBar[MAXSYM];
int      g_setupDir[MAXSYM];
double   g_setupLevel[MAXSYM];     // the pullback's extreme (stop reference)
double   g_setupScore[MAXSYM];
double   g_setupAvg[MAXSYM];       // average candle size at the setup (for the stop buffer)
int      g_setupAge[MAXSYM];       // closed candles since the setup armed
double   g_lastTraded[MAXSYM];     // pullback level already traded
string   g_why[MAXSYM];

//--- day
double   g_dayBal   = 0;
datetime g_dayStart = 0;

CTrade   g_trade;

//==================================================================
//  STRUCTURE (same rules as XAUScalper: major structure, closed candles)
//==================================================================
struct Structure
  {
   int    trend;        // +1 up, -1 down, 0 not known yet
   int    breakAge;     // candles since the last break (1 = last closed candle)
   double protect;      // protected swing
   double x;            // impulse extreme since the last break
   int    xIdx;
   bool   locked;       // a swing formed at the impulse extreme: the pullback has started
   double sh, sl;
   double breakLevel;
   bool   breakShift;
  };

bool IsSwingHigh(MqlRates &r[], const int s, const int k)
  {
   for(int j = 1; j <= k; j++)
      if(r[s].high < r[s - j].high || r[s].high <= r[s + j].high)
         return false;
   return true;
  }

bool IsSwingLow(MqlRates &r[], const int s, const int k)
  {
   for(int j = 1; j <= k; j++)
      if(r[s].low > r[s - j].low || r[s].low >= r[s + j].low)
         return false;
   return true;
  }

double LowestLow(MqlRates &r[], const int from, const int to)
  {
   double v = r[from].low;
   for(int j = from; j <= to; j++)
      v = MathMin(v, r[j].low);
   return v;
  }

double HighestHigh(MqlRates &r[], const int from, const int to)
  {
   double v = r[from].high;
   for(int j = from; j <= to; j++)
      v = MathMax(v, r[j].high);
   return v;
  }

// r[] is series-ordered (index 0 = newest). Reads the whole window chronologically.
bool ScanStructure(MqlRates &r[], const int n, Structure &st)
  {
   st.trend = 0;  st.breakAge = 0;  st.protect = 0;  st.x = 0;  st.xIdx = 0;  st.locked = false;
   st.sh = 0;  st.sl = 0;  st.breakLevel = 0;  st.breakShift = false;
   int k = InpSwingBars;
   if(n < 4 * k + 20)
      return false;
   double sh = 0, sl = 0;
   int    shI = 0, slI = 0;
   bool   shB = true, slB = true;
   for(int i = n - k - 2; i >= 1; i--)
     {
      int  s   = i + k;
      bool swH = (s + k < n) && IsSwingHigh(r, s, k);
      bool swL = (s + k < n) && IsSwingLow(r, s, k);
      if(swH) { st.sh = r[s].high; }
      if(swL) { st.sl = r[s].low; }

      if(st.trend == 0)
        {
         if(swH) { sh = r[s].high;  shI = s;  shB = false; }
         if(swL) { sl = r[s].low;   slI = s;  slB = false; }
         if(!shB && r[i].close > sh)
           {
            st.trend = 1;  st.breakShift = true;  st.breakLevel = sh;  st.protect = LowestLow(r, i, shI);
            st.breakAge = i;  st.x = r[i].high;  st.xIdx = i;  st.locked = false;
           }
         else if(!slB && r[i].close < sl)
           {
            st.trend = -1;  st.breakShift = true;  st.breakLevel = sl;  st.protect = HighestHigh(r, i, slI);
            st.breakAge = i;  st.x = r[i].low;  st.xIdx = i;  st.locked = false;
           }
         continue;
        }

      if(st.trend > 0)
        {
         if(!st.locked && r[i].high >= st.x) { st.x = r[i].high;  st.xIdx = i; }
         if(!st.locked && swH && s == st.xIdx)
            st.locked = true;
         if(st.locked && r[i].close > st.x)
           {
            st.protect = LowestLow(r, i, st.xIdx);  st.breakLevel = st.x;  st.breakShift = false;
            st.breakAge = i;  st.x = r[i].high;  st.xIdx = i;  st.locked = false;
           }
         else if(r[i].close < st.protect)
           {
            st.breakLevel = st.protect;  st.protect = HighestHigh(r, i, st.xIdx);  st.trend = -1;
            st.breakShift = true;  st.breakAge = i;  st.x = r[i].low;  st.xIdx = i;  st.locked = false;
           }
        }
      else
        {
         if(!st.locked && r[i].low <= st.x) { st.x = r[i].low;  st.xIdx = i; }
         if(!st.locked && swL && s == st.xIdx)
            st.locked = true;
         if(st.locked && r[i].close < st.x)
           {
            st.protect = HighestHigh(r, i, st.xIdx);  st.breakLevel = st.x;  st.breakShift = false;
            st.breakAge = i;  st.x = r[i].low;  st.xIdx = i;  st.locked = false;
           }
         else if(r[i].close > st.protect)
           {
            st.breakLevel = st.protect;  st.protect = LowestLow(r, i, st.xIdx);  st.trend = 1;
            st.breakShift = true;  st.breakAge = i;  st.x = r[i].high;  st.xIdx = i;  st.locked = false;
           }
        }
     }
   return true;
  }

//==================================================================
//  SETUP READING (pullback only; never chases a break)
//==================================================================
// Reads one symbol's closed candles. Returns true when a NEW setup is armed on the last closed candle.
bool ReadSymbol(const int i)
  {
   string sym = g_sym[i];
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int n = CopyRates(sym, InpTF, 0, LOOKN, r);
   if(n < 60)
     {
      g_why[i] = "no data";
      return false;
     }
   Structure st;
   if(!ScanStructure(r, n, st) || st.trend == 0)
     {
      g_why[i] = "no break of structure yet";
      return false;
     }
   int d  = st.trend;
   int ba = st.breakAge;
   string side = d > 0 ? "UP" : "DOWN";

   double avg = 0;
   for(int j = 1; j <= 20; j++)
      avg += r[j].high - r[j].low;
   avg /= 20.0;

   if(ba < 2)
     {
      g_why[i] = side + ": just broke, waiting for the pullback";
      return false;
     }
   // spike filter: a move made of abnormal candles (news, liquidation) is not trusted
   if(InpSpikeMult > 0)
     {
      double base = 0;
      int    cnt  = 0;
      for(int j = ba + 1; j <= ba + 50 && j < n; j++)
        {
         base += r[j].high - r[j].low;
         cnt++;
        }
      if(cnt > 10)
        {
         base /= cnt;
         int upto = MathMin(MathMax(ba, InpSpikeCooldown), n - 1);
         for(int j = 1; j <= upto; j++)
            if(r[j].high - r[j].low > InpSpikeMult * base)
              {
               g_why[i] = side + ": spike candle, waiting for normal structure";
               return false;
              }
        }
     }
   // impulse extreme after the break
   int    xi = ba;
   double X  = d > 0 ? r[ba].high : r[ba].low;
   for(int j = ba - 1; j >= 1; j--)
      if(d > 0 ? r[j].high > X : r[j].low < X)
        {
         X  = d > 0 ? r[j].high : r[j].low;
         xi = j;
        }
   if(xi <= 1)
     {
      g_why[i] = side + ": the move is still running";
      return false;
     }
   // deepest point of the pullback after the impulse extreme
   double PB = d > 0 ? r[xi - 1].low : r[xi - 1].high;
   for(int j = xi - 1; j >= 1; j--)
      if(d > 0 ? r[j].low < PB : r[j].high > PB)
         PB = d > 0 ? r[j].low : r[j].high;
   double P = st.protect;
   if(avg > 0 && d * (X - P) < InpMinMoveCandles * avg)
     {
      g_why[i] = side + ": move too small (range)";
      return false;
     }
   double pct  = (InpStrategy == 1) ? InpDeepPct : InpPullbackPct;
   double zone = X - (X - P) * pct / 100.0;
   if(InpStrategy == 2)
     {
      // breakout retest: a fresh break of structure, price comes back to the broken level and turns
      if(!st.breakShift || ba > InpEntryWindow + 5 || st.breakLevel <= 0)
        {
         g_why[i] = side + ": no fresh break to retest";
         return false;
        }
      double lvl = st.breakLevel;
      double zb  = lvl + d * 0.5 * avg;
      bool   back = d > 0 ? MathMin(r[1].low, r[2].low) <= zb : MathMax(r[1].high, r[2].high) >= zb;
      bool   turnB = d > 0 ? (r[1].close > r[1].open && r[1].close > r[2].high && back && r[1].close > lvl)
                           : (r[1].close < r[1].open && r[1].close < r[2].low && back && r[1].close < lvl);
      if(!turnB)
        {
         g_why[i] = side + ": waiting for a retest of the broken level";
         return false;
        }
      PB   = lvl;     // the stop sits beyond the broken level
      zone = zb;
     }
   else
     {
      if(d * (PB - zone) > 0)
        {
         g_why[i] = StringFormat("%s: waiting for pullback to %s", side, DoubleToString(zone, (int)SymbolInfoInteger(sym, SYMBOL_DIGITS)));
         return false;
        }
      if(d * (PB - P) <= 0)
        {
         g_why[i] = side + ": pullback went through the protective swing";
         return false;
        }
      // the turn: a candle in the trend's direction closing beyond the previous candle, from the zone
      bool turn = d > 0 ? (r[1].close > r[1].open && r[1].close > r[2].high && MathMin(r[1].low, r[2].low) <= zone)
                        : (r[1].close < r[1].open && r[1].close < r[2].low && MathMax(r[1].high, r[2].high) >= zone);
      if(!turn)
        {
         g_why[i] = side + ": in the pullback zone, waiting for the reversal candle";
         return false;
        }
     }
   if(PB == g_lastTraded[i])
     {
      g_why[i] = side + ": this pullback was already traded";
      return false;
     }
   // no buying at the top of the recent range, no selling at the bottom
   int    lb = MathMin(InpRangeLookback, n - 1);
   double hh = r[1].high, ll = r[1].low;
   for(int j = 2; j <= lb; j++)
     {
      hh = MathMax(hh, r[j].high);
      ll = MathMin(ll, r[j].low);
     }
   if(d > 0 && hh > X + avg * 0.01 && r[1].close >= hh - avg)
     {
      g_why[i] = "UP: too close to the range high";
      return false;
     }
   if(d < 0 && ll < X - avg * 0.01 && r[1].close <= ll + avg)
     {
      g_why[i] = "DOWN: too close to the range low";
      return false;
     }

   // score 0..1: how strong the turn is (body share) and how big the impulse was (in candles)
   double rng     = r[1].high - r[1].low;
   double body    = rng > 0 ? MathAbs(r[1].close - r[1].open) / rng : 0;
   double impulse = d * (X - P);
   double size    = avg > 0 ? MathMin(1.0, impulse / (10.0 * avg)) : 0;
   g_setupDir[i]   = d;
   g_setupLevel[i] = PB;
   g_setupScore[i] = 0.5 * body + 0.5 * size;
   g_setupAvg[i]   = avg;
   g_setupAge[i]   = 0;
   g_why[i]        = side + ": setup armed";
   return true;
  }

//==================================================================
//  RISK, ORDERS
//==================================================================
// Lot that risks InpRiskPct of the balance over distance dist (price units). 0 = not possible.
double RiskLot(const string sym, const double dist)
  {
   double ts = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_SIZE);
   double tv = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_VALUE);
   if(ts <= 0 || tv <= 0 || dist <= 0)
      return 0;
   double lossPerLot = dist / ts * tv;
   double money      = AccountInfoDouble(ACCOUNT_BALANCE) * InpRiskPct / 100.0;
   double mn   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double mx   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   if(step <= 0 || mn <= 0 || lossPerLot <= 0)
      return 0;
   double lot = MathFloor(money / lossPerLot / step) * step;
   if(lot < mn)
      return 0;                                   // even the smallest lot risks more than allowed
   lot = MathMin(lot, mx);
   int dg = (int)MathRound(-MathLog10(step));
   return NormalizeDouble(lot, MathMax(dg, 0));
  }

bool StopImproves(const int dir, const double want, const double cur, const double tick)
  {
   if(cur <= 0)
      return true;
   return dir > 0 ? (want > cur + tick) : (want < cur - tick);
  }

// Lock shared by every copy of XScanner on this account (login + magic, no symbol)
string LockKey()
  {
   return StringFormat("XSLOCK_%I64d_%d", AccountInfoInteger(ACCOUNT_LOGIN), InpMagic);
  }

// Count of our open positions (any symbol)
int CountOpen()
  {
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) != 0 && PositionGetInteger(POSITION_MAGIC) == InpMagic)
         n++;
   return n;
  }

// Journal: one CSV row per event
void Journal(const string row)
  {
   string name = "XScanner_journal.csv";
   int h = FileOpen(name, FILE_READ | FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
      return;
   FileSeek(h, 0, SEEK_END);
   FileWriteString(h, row + "\r\n");
   FileClose(h);
  }

// Opens the setup of symbol i if it passes every check. Returns true when an order was sent.
bool TryOpen(const int i)
  {
   string sym = g_sym[i];
   int    dir = g_setupDir[i];
   MqlTick tk;
   if(!SymbolInfoTick(sym, tk) || tk.ask <= 0 || tk.bid <= 0)
      return false;
   double entry  = dir > 0 ? tk.ask : tk.bid;
   double spread = tk.ask - tk.bid;
   int    digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double buffer = spread + MathMax(InpStopBufferCandles * g_setupAvg[i], entry * InpStopFloorPct / 100.0);
   double stop   = NormalizeDouble(g_setupLevel[i] - dir * buffer, digits);
   double dist   = dir * (entry - stop);
   if(dist <= 0)
     {
      g_why[i] = "price already beyond the stop";
      return false;
     }
   if(dist < entry * InpMinStopPct / 100.0)
     {
      g_why[i] = "stop too close";
      return false;
     }
   if(dist > entry * InpMaxStopPct / 100.0)
     {
      g_why[i] = "stop too far";
      return false;
     }
   if(spread > dist * InpMaxSpreadPct / 100.0)
     {
      g_why[i] = "spread too wide";
      return false;
     }
   double stopsLevel = SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(sym, SYMBOL_POINT);
   if(dist < stopsLevel)
     {
      g_why[i] = "stop inside the broker's minimum distance";
      return false;
     }
   double lot = RiskLot(sym, dist);
   if(lot <= 0)
     {
      g_why[i] = "smallest lot risks more than InpRiskPct";
      return false;
     }
   double tp = NormalizeDouble(entry + dir * InpTP3R * dist, digits);
   stop      = NormalizeDouble(stop, digits);
   string cm = InpComment + " S" + IntegerToString(InpStrategy) + " " + sym;

   // account-wide lock: another copy of XScanner (another chart or terminal) may be sending right now
   string lk = LockKey();
   // held only while this order is being sent (a few seconds at most)
   if(GlobalVariableCheck(lk) && TimeCurrent() - (datetime)GlobalVariableGet(lk) < 5)
     {
      g_why[i] = "another chart is sending an order: waiting";
      return false;
     }
   GlobalVariableSet(lk, (double)TimeCurrent());

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(InpSlippage);
   bool ok = dir > 0 ? g_trade.Buy(lot, sym, 0, stop, tp, cm) : g_trade.Sell(lot, sym, 0, stop, tp, cm);
   GlobalVariableDel(lk);
   if(!ok)
     {
      g_why[i] = "order failed: " + IntegerToString((int)g_trade.ResultRetcode());
      return false;
     }
   // remember this trade's risk (for the breakeven and TP stops) under the position ticket
   for(int p = PositionsTotal() - 1; p >= 0; p--)
     {
      ulong t = PositionGetTicket(p);
      if(t == 0 || PositionGetString(POSITION_SYMBOL) != sym || PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      GlobalVariableSet(StringFormat("XS_R_%I64u", t), dist);
      break;
     }
   g_lastTraded[i] = g_setupLevel[i];
   g_setupDir[i]   = 0;
   g_setupAge[i]   = 0;
   g_why[i]        = "traded";
   Journal(StringFormat("%s,OPEN,%s,%s,%.5f,%.5f,%.5f,%.2f,%.2f,%.3f",
                        TimeToString(TimeCurrent(), TIME_DATE | TIME_MINUTES), sym, dir > 0 ? "BUY" : "SELL",
                        entry, stop, tp, lot, dist, g_setupScore[i]));
   return true;
  }

// Stops of every open position: breakeven, then TP1, then TP2, as price reaches each level.
void ManageOpen()
  {
   for(int p = PositionsTotal() - 1; p >= 0; p--)
     {
      ulong t = PositionGetTicket(p);
      if(t == 0 || PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      string sym   = PositionGetString(POSITION_SYMBOL);
      int    dir   = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double tp    = PositionGetDouble(POSITION_TP);
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      string key = StringFormat("XS_R_%I64u", t);
      double R = GlobalVariableCheck(key) ? GlobalVariableGet(key) : (sl > 0 ? MathAbs(entry - sl) : 0);
      if(R <= 0)
         continue;
      MqlTick tk;
      if(!SymbolInfoTick(sym, tk))
         continue;
      double spread = tk.ask - tk.bid;
      double price  = dir > 0 ? tk.bid : tk.ask;
      // best price since the trade opened (candles plus live price), so a touch is not missed
      double best = price;
      int    shift = iBarShift(sym, InpTF, opened, false);
      if(shift >= 0)
        {
         int hi = iHighest(sym, InpTF, MODE_HIGH, shift + 1, 0);
         int lo = iLowest(sym, InpTF, MODE_LOW, shift + 1, 0);
         if(hi >= 0 && lo >= 0)
            best = dir > 0 ? MathMax(best, iHigh(sym, InpTF, hi)) : MathMin(best, iLow(sym, InpTF, lo));
        }
      double want = 0;
      double levels[4];
      levels[0] = entry + dir * spread;                  // breakeven stop: entry + spread
      levels[1] = entry + dir * InpTP1R * R;             // TP1
      levels[2] = entry + dir * InpTP2R * R;             // TP2
      double trig[3];
      trig[0] = entry + dir * InpBreakevenR * R;         // breakeven trigger
      trig[1] = levels[1];
      trig[2] = levels[2];
      if(dir * (best - trig[0]) >= 0) want = levels[0];
      if(dir * (best - trig[1]) >= 0) want = levels[1];
      if(dir * (best - trig[2]) >= 0) want = levels[2];
      if(want == 0)
         continue;
      int    digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
      double point  = SymbolInfoDouble(sym, SYMBOL_POINT);
      want = NormalizeDouble(want, digits);
      if(!StopImproves(dir, want, sl, point))
         continue;
      // the new stop must be on the right side of the live price
      double stopsLevel = SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL) * point;
      if(dir * (price - want) < stopsLevel)
         continue;
      g_trade.SetExpertMagicNumber(InpMagic);
      g_trade.PositionModify(t, want, tp);
     }
  }

// Net bot result today (closed deals + open positions), using deals since the day started.
double DayPL()
  {
   double pl = 0;
   if(HistorySelect(g_dayStart, TimeCurrent() + 60))
     {
      int total = HistoryDealsTotal();
      for(int i = 0; i < total; i++)
        {
         ulong d = HistoryDealGetTicket(i);
         if(d == 0 || HistoryDealGetInteger(d, DEAL_MAGIC) != InpMagic)
            continue;
         pl += HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP)
               + HistoryDealGetDouble(d, DEAL_COMMISSION) + HistoryDealGetDouble(d, DEAL_FEE);
        }
     }
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) != 0 && PositionGetInteger(POSITION_MAGIC) == InpMagic)
         pl += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   return pl;
  }

// Starts a new day at the server's midnight: the starting balance is taken then and kept.
void DayCheck()
  {
   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);
   now.hour = 0;  now.min = 0;  now.sec = 0;
   datetime today = StructToTime(now);
   if(g_dayStart != today)
     {
      g_dayStart = today;
      g_dayBal   = AccountInfoDouble(ACCOUNT_BALANCE);
      GlobalVariableSet("XS_DAYSTART", (double)g_dayStart);
      GlobalVariableSet("XS_DAYBAL", g_dayBal);
     }
  }

//==================================================================
//  MAIN LOOP
//==================================================================
void Engine()
  {
   DayCheck();
   ManageOpen();

   // age the armed setups once per new closed candle of their symbol
   for(int i = 0; i < g_nsym; i++)
     {
      datetime bar = iTime(g_sym[i], InpTF, 0);
      if(bar == 0 || bar == g_lastBar[i])
         continue;
      g_lastBar[i] = bar;
      if(g_setupDir[i] != 0)
        {
         g_setupAge[i]++;
         if(g_setupAge[i] >= InpEntryWindow)
           {
            g_setupDir[i] = 0;
            g_why[i] = "setup expired";
           }
        }
      ReadSymbol(i);
     }

   // every armed setup is tried, best-ranked first; the daily target is checked before each order
   bool tried[MAXSYM];
   for(int i = 0; i < g_nsym; i++)
      tried[i] = false;
   while(true)
     {
      double target  = g_dayBal * InpDailyTargetPct / 100.0;
      bool   reached = InpDailyTargetPct > 0 && g_dayBal > 0 && DayPL() >= target;
      if(reached)
         return;

      int    best = -1;
      double bestScore = -1;
      for(int i = 0; i < g_nsym; i++)
         if(!tried[i] && g_setupDir[i] != 0 && g_setupScore[i] >= InpMinScore && g_setupScore[i] > bestScore)
           {
            best = i;
            bestScore = g_setupScore[i];
           }
      if(best < 0)
         return;
      tried[best] = true;
      TryOpen(best);
     }
  }

// One label on the chart. Chart objects stay on this chart when the window is redrawn.
void PanelLine(const int idx, const string text, const color clr)
  {
   string name = PANEL_PREFIX + IntegerToString(idx);
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, 10);
      ObjectSetInteger(0, name, OBJPROP_YDISTANCE, 24 + idx * 15);
      ObjectSetString(0, name, OBJPROP_FONT, "Consolas");
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 9);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
     }
   ObjectSetString(0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
  }

void ShowStatus()
  {
   PanelLine(0, StringFormat("XScanner v1.02 | %d pairs | open %d", g_nsym, CountOpen()), clrWhite);
   PanelLine(1, StringFormat("day P/L %.2f  target %.2f", DayPL(), g_dayBal * InpDailyTargetPct / 100.0), clrSilver);
   for(int i = 0; i < g_nsym; i++)
     {
      string dirText = g_setupDir[i] > 0 ? "BUY " : (g_setupDir[i] < 0 ? "SELL" : "    ");
      color  clr     = g_setupDir[i] > 0 ? clrLimeGreen : (g_setupDir[i] < 0 ? clrTomato : clrGray);
      PanelLine(2 + i, StringFormat("%-10s %s %s", g_sym[i], dirText, g_why[i]), clr);
     }
   ChartRedraw(0);
   WriteStatusFile();
  }

// Writes the state to MQL5/Files/XScanner_status.json for the local dashboard (read only, no account data)
void WriteStatusFile()
  {
   int h = FileOpen("XScanner_status.json", FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
      return;
   string j = StringFormat("{\"time\":\"%s\",\"open\":%d,\"dayPL\":%.2f,\"dayTarget\":%.2f,\"pairs\":[",
                           TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS), CountOpen(), DayPL(),
                           g_dayBal * InpDailyTargetPct / 100.0);
   for(int i = 0; i < g_nsym; i++)
     {
      if(i > 0)
         j += ",";
      j += StringFormat("{\"symbol\":\"%s\",\"direction\":%d,\"score\":%.2f,\"status\":\"%s\"}",
                        g_sym[i], g_setupDir[i], g_setupScore[i], g_why[i]);
     }
   j += "]}";
   FileWriteString(h, j);
   FileClose(h);
  }

int OnInit()
  {
   string parts[];
   int n = StringSplit(InpSymbols, ',', parts);
   g_nsym = 0;
   for(int i = 0; i < n && g_nsym < MAXSYM; i++)
     {
      string sym = parts[i];
      StringTrimLeft(sym);
      StringTrimRight(sym);
      if(sym == "")
         continue;
      // gold is never traded by this EA, even if an old saved input list still names it
      if(StringFind(sym, "XAU") == 0)
        {
         Print("XScanner: skipped ", sym, " (gold is not traded by this EA)");
         continue;
        }
      if(!SymbolSelect(sym, true))
        {
         Print("XScanner: symbol not available on this broker: ", sym);
         continue;
        }
      g_sym[g_nsym]        = sym;
      g_lastBar[g_nsym]    = 0;
      g_setupDir[g_nsym]   = 0;
      g_setupLevel[g_nsym] = 0;
      g_setupScore[g_nsym] = 0;
      g_setupAvg[g_nsym]   = 0;
      g_setupAge[g_nsym]   = 0;
      g_lastTraded[g_nsym] = 0;
      g_why[g_nsym]        = "waiting";
      g_nsym++;
     }
   if(g_nsym == 0)
     {
      Print("XScanner: no usable symbols in InpSymbols");
      return INIT_PARAMETERS_INCORRECT;
     }
   // restore the day's starting balance if the EA restarted on the same day
   if(GlobalVariableCheck("XS_DAYSTART") && GlobalVariableCheck("XS_DAYBAL"))
     {
      g_dayStart = (datetime)(long)GlobalVariableGet("XS_DAYSTART");
      g_dayBal   = GlobalVariableGet("XS_DAYBAL");
     }
   DayCheck();
   EventSetTimer(MathMax(1, InpScanSec));
   Print("XScanner started on ", g_nsym, " symbols");
   Engine();
   ShowStatus();
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectsDeleteAll(0, PANEL_PREFIX);
   ChartRedraw(0);
  }

void OnTimer()
  {
   Engine();
   ShowStatus();
  }

void OnTick()
  {
   // Exits are also checked on every tick, so a stop moves as soon as the level is touched
   ManageOpen();
  }
