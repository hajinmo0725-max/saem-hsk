"""Pool history helpers: time-weighted mean tick from swap events and reference-venue ticks."""
import csv, math, bisect, random, sys
import numpy as np
import os
D=os.path.join(os.path.dirname(os.path.abspath(__file__)),'..','data','')
sw=[(int(r['ts']),int(r['tick']),int(r['amount1'])/1e6) for r in csv.DictReader(open(D+'swaps.csv'))]
ts=[s[0] for s in sw]; tk=[s[1] for s in sw]
# cumulative integral of tick step function from ts[0]
cum=[0.0]
for i in range(1,len(sw)): cum.append(cum[-1]+tk[i-1]*(ts[i]-ts[i-1]))
def integ(T):
    i=bisect.bisect_right(ts,T)-1
    if i<0: return None
    return cum[i]+tk[i]*(T-ts[i])
def twap(T,w=600):
    a=integ(T-w); b=integ(T)
    if a is None or b is None: return None
    return (b-a)/w
def spot(T):
    i=bisect.bisect_right(ts,T)-1
    return tk[i] if i>=0 else None
ku=[(int(r['ts']),float(r['close']),float(r['quoteVolume'])) for r in csv.DictReader(open(D+'cex_kucoin_5m.csv'))]
kts=[k[0] for k in ku]
LOG=math.log(1.0001)
def cex_tick(T):
    # last candle fully closed at or before T (candle ts = open time)
    i=bisect.bisect_right(kts,T-300)-1
    if i<0: return None
    return math.log(ku[i][1]*1e-12)/LOG
def flow(T,w=3600):
    i=bisect.bisect_right(ts,T-w); j=bisect.bisect_right(ts,T)
    return j-i, sum(s[2] for s in sw[i:j])
