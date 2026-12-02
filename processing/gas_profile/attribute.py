"""Per-function exclusive gas for the traced batch. Run via trace.sh (cwd = work dir)."""
import json,re,glob,collections,sys,os
REPO=os.environ['GAS_REPO']
art=json.load(open('out/Engine.sol/Engine.json'))
code=bytes.fromhex(art['deployedBytecode']['object'][2:]); smap=art['deployedBytecode']['sourceMap'].split(';')
# pc -> instruction index
pc2i={}; pc=0; i=0
while pc<len(code):
    pc2i[pc]=i; op=code[pc]; pc+=1+(op-0x5f if 0x60<=op<=0x7f else 0); i+=1
ent=[]; s=l=f=0; j=''
for e in smap:
    p=e.split(':')
    if len(p)>0 and p[0]!='': s=int(p[0])
    if len(p)>1 and p[1]!='': l=int(p[1])
    if len(p)>2 and p[2]!='': f=int(p[2])
    ent.append((s,l,f))
id2path={}
for a in glob.glob('out/*/*.json'):
    try:
        d=json.load(open(a)); 
        if 'id' in d and 'ast' in d: id2path[d['id']]=d['ast'].get('absolutePath')
    except Exception: pass
engid=art.get('id'); print('engine source id',engid,'known ids',len(id2path), 'instrs',i,'map entries',len(ent))
srcs={}
def funcs_for(fid):
    if fid in srcs: return srcs[fid]
    path=id2path.get(fid) if fid!=engid else 'src/Engine.sol'
    if not path or not os.path.exists(os.path.join(REPO,path)): srcs[fid]=(path or f'file{fid}',None,None); return srcs[fid]
    txt=open(os.path.join(REPO,path),'rb').read()
    fs=[(m.start(),m.group(1).decode()) for m in re.finditer(rb'\n\s*function\s+(\w+)\s*\(',txt)]
    srcs[fid]=(path,fs,txt); return srcs[fid]
import bisect
def where(pc):
    i=pc2i.get(pc)
    if i is None or i>=len(ent): return ('?','?')
    s,l,f=ent[i]
    if f<0 or f>100000: return ('<generated>','<generated>')
    path,fs,txt=funcs_for(f)
    if fs is None: return (path,'?')
    k=bisect.bisect_right([x[0] for x in fs],s)-1
    return (os.path.basename(path), fs[k][1] if k>=0 else '<top>')
tr=json.load(open('trace.json'))['result']['structLogs']
print('steps',len(tr))
CLS={}
def cls(op):
    if op.startswith(('PUSH','DUP','SWAP','POP')): return 'stack'
    if op=='SLOAD': return 'sload'
    if op=='SSTORE': return 'sstore'
    if op in ('TLOAD','TSTORE'): return 'transient'
    if op in ('JUMP','JUMPI','JUMPDEST'): return 'jump'
    if op in ('MLOAD','MSTORE','MSTORE8','MCOPY','CALLDATACOPY','CALLDATALOAD','RETURNDATACOPY','CODECOPY'): return 'mem'
    if op in ('KECCAK256','SHA3'): return 'keccak'
    if op in ('CALL','STATICCALL','DELEGATECALL'): return 'call'
    if op.startswith('LOG'): return 'log'
    return 'arith'
fn=collections.Counter(); fncls=collections.defaultdict(collections.Counter); total_cls=collections.Counter(); depthgas=collections.Counter(); fncount=collections.Counter()
n=len(tr)
# exclusive cost per step
last={}  # depth -> index of last step at that depth
child_used=collections.Counter()
def attribute(st,cost):
    d=st['depth']; depthgas[d]+=cost
    if d%2==1:
        w=where(st['pc']); c=cls(st['op']); fn[w]+=cost; fncls[w][c]+=cost; total_cls[c]+=cost; fncount[w]+=1
    else:
        total_cls['MECHANIC']+=cost
for idx in range(n):
    st=tr[idx]; d=st['depth']
    nxt=tr[idx+1] if idx+1<n else None
    if nxt is None: attribute(st,st['gasCost']); break
    if nxt['depth']==d: attribute(st,st['gas']-nxt['gas'])
    elif nxt['depth']>d: last[d]=idx   # call: resolve on return
    else:
        # returning from d to d-1 (or lower): this step's own cost
        attribute(st,st['gasCost'] if st['op'] not in ('RETURN','REVERT','STOP') else st['gasCost'])
        ci=last.get(nxt['depth'])
        if ci is not None:
            call=tr[ci]; first=tr[ci+1]
            child_total=first['gas']-st['gas']+st['gasCost']
            attribute(call,(call['gas']-nxt['gas'])-child_total)
eng=sum(v for d,v in depthgas.items() if d%2==1); tot=sum(depthgas.values())
print('total traced',tot,'engine(odd depths)',eng,'mechanics',tot-eng, 'by depth',dict(sorted(depthgas.items())))
print('\nEngine-frame op classes:'); 
for c,v in total_cls.most_common(): print(f'  {c:10s} {v:8d} {v/tot*100:5.1f}%')
print('\nTop source functions by exclusive gas (share of total traced):')
for w,v in fn.most_common(45):
    cs=fncls[w]; print(f'  {v:7d} {v/tot*100:5.1f}%  {w[0]}:{w[1]:34s} stack {cs["stack"]:6d} jump {cs["jump"]:6d} sload {cs["sload"]:6d} sstore {cs["sstore"]:6d} tr {cs["transient"]:5d} mem {cs["mem"]:5d} kec {cs["keccak"]:5d} call {cs["call"]:5d} arith {cs["arith"]:6d}')
json.dump({f'{k[0]}:{k[1]}':v for k,v in fn.items()},open('fn.json','w'))
