import sys, csv, collections
rows=list(csv.DictReader(open(sys.argv[1]),delimiter='\t'))
for r in rows:
    for k in ['regret','wchosen','wbest']: r[k]=float(r[k])
    for k in ['live','oplive','stam','turn','ncand']: r[k]=int(r[k])
rows=[r for r in rows if r['turn']>0]
n=len(rows)
contested=[r for r in rows if 0.05<r['wbest'] and r['wchosen']<0.95]
print(f"decisions sampled (turn>0): {n}; contested (not decided): {len(contested)}")
for thr in [0.15,0.25,0.4]:
    b=[r for r in rows if r['regret']>=thr]
    print(f" regret>={thr}: {len(b)} ({len(b)/n*100:.1f}% of all, {len(b)/max(1,len(contested))*100:.1f}% of contested)")
print("mean regret all %.3f contested %.3f" % (sum(r['regret'] for r in rows)/n, sum(r['regret'] for r in contested)/max(1,len(contested))))
def tab(key, sub, thr=0.25, top=25):
    c=collections.Counter(key(r) for r in sub)
    b=collections.Counter(key(r) for r in sub if r['regret']>=thr)
    s=collections.defaultdict(float)
    for r in sub: s[key(r)]+=r['regret']
    print(f"\n{'key':<40} {'n':>5} {'big':>5} {'big%':>6} {'meanreg':>8} {'share_of_total_regret':>8}")
    tot=sum(r['regret'] for r in sub)
    for k,v in c.most_common(top):
        print(f"{str(k):<40} {v:>5} {b[k]:>5} {b[k]/v*100:>5.1f}% {s[k]/v:>8.3f} {s[k]/tot*100:>7.1f}%")
print("\n== by chosen category"); tab(lambda r:r['cat'], rows)
print("\n== by (chosen -> best) category, regret>=0.25 only counted in big"); tab(lambda r:(r['cat'],r['bestcat']), rows)
print("\n== by phase (live,oplive)"); tab(lambda r:(r['live'],r['oplive']), rows)
print("\n== by stamina"); tab(lambda r:r['stam'], rows)
print("\n== by opponent"); tab(lambda r:r['opp'], rows)
print("\n== by result"); tab(lambda r:r['result'], rows)
print("\n== chosen move (status/custom0 only)"); tab(lambda r:r['move'], [r for r in rows if r['cat'] in ('status','custom0')], top=30)
print("\n== best move when big regret"); 
c=collections.Counter((r['bestcat'],r['bestmove']) for r in rows if r['regret']>=0.25)
for k,v in c.most_common(25): print(" ",k,v)
