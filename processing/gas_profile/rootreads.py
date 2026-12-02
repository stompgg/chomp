"""Root-frame SLOADs by storage family, and re-reads inside one call-free window. Slot offsets follow the BattleConfig layout; update them when it changes."""
import json,collections,os
from Crypto.Hash import keccak
def K(*parts):
    h=keccak.new(digest_bits=256); h.update(b''.join(p.to_bytes(32,'big') for p in parts)); return int.from_bytes(h.digest(),'big')
exec(open(os.path.join(os.path.dirname(os.path.abspath(__file__)),'attribute.py')).read().split("tr=json.load")[0])
m=json.load(open('meta.json')); bk=int(m['battleKey'],16); sk=int(m['storageKey'],16)
bd=K(bk,5); cfg=K(sk,7); fam={bd:'BD0',bd+1:'BD1',cfg+125:'C125steps'}
for i in range(7): fam[cfg+i]=f'C{i}'
for i in range(48): fam[cfg+7+i]='team'; fam[cfg+55+i]='team'
for i in range(8): fam[cfg+103+i]='MonState'; fam[cfg+111+i]='MonState'
r=json.load(open('trace.json'))['result']; tr=r['structLogs']
print('tx gas',r['gas'],'steps',len(tr))
c=collections.Counter(); byfam=collections.Counter(); win=0; seen=set(); perwin=collections.Counter(); redundant=collections.Counter()
winseen=set()
for i,s in enumerate(tr):
    if s['depth']!=1:
        continue
    if i>0 and tr[i-1]['depth']>1: winseen=set()   # returned from a call: new window
    if s['op']=='SLOAD':
        slot=int(s['stack'][-1],16); f=fam.get(slot,'other'); fn=where(s['pc'])[1]
        byfam[f]+=1
        if slot in winseen: redundant[(f,fn)]+=1
        winseen.add(slot)
    elif s['op']=='SSTORE':
        winseen.add(int(s['stack'][-1],16))
print('root SLOADs by family',dict(byfam.most_common()))
print('root in-window re-reads (slot already read/written since last external call):',sum(redundant.values()))
for (f,fn),v in redundant.most_common(40): print(f'  {v:4d} {f:10s} {fn}')
