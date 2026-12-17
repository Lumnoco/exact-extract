"""the pump-flow fix: compare telemetry register 18 (tflow) with the pumped-volume (register 7) rate.

Usage: python3 tools/pump_flow_fit.py <copy of shots.sqlite>
Query a COPY of a backup, never the original.
"""
import sqlite3,struct,sys,math,collections
c=sqlite3.connect(sys.argv[1])
rows=collections.defaultdict(list)
for sid,t,b in c.execute("select shot_id,time,registers from sample where shot_id>=160 order by shot_id,seq"):
    r=struct.unpack(">22H",b); rows[sid].append((t,r[18],r[7],r[13],r[19]))
for W in (1.0,2.0,3.0):
  st=collections.Counter(); n=0; ratio=[]
  for sid,L in rows.items():
    for i,(t,f,pv,_,_) in enumerate(L):
      j=i
      while j>0 and t-L[j][0]<W: j-=1
      dt=t-L[j][0]
      if dt<W*0.8 or pv<=L[j][2]: continue
      rate=(pv-L[j][2])/dt
      if rate<0.3: continue
      n+=1
      st['floor']+= f==math.floor(rate); st['round']+= f==round(rate); st['f<rate']+= f<=rate+0.05
      ratio.append(f/rate)
  ratio.sort()
  print(f"W={W}s n={n} exact floor={st['floor']/n:.2f} round={st['round']/n:.2f} reg<=rate={st['f<rate']/n:.2f} median reg/rate={ratio[n//2]:.2f}")
