import re,collections
def load(f):
    d={}; other={}
    for l in open(f,errors='replace'):
        l=l.rstrip('\n')
        m=re.match(r'^(.*?) : (\w+)$',l)
        if m: d.setdefault(m[1],m[2])
        else: other[l]=1
    return d,other
a,ao=load('pb.all'); b,bo=load('pz.all')
miss=collections.defaultdict(list); kinds=[]
for k,v in a.items():
    if k not in b:
        p,_,n=k.rpartition('.'); miss[p or 'global'].append(n if p else k)
    elif b[k]!=v: kinds.append(f'{k}: {v}->{b[k]}')
print(len(a),len(b),'missing',sum(map(len,miss.values())))
for p,n in sorted(miss.items()): print(f'[{p}] '+' '.join(sorted(n)))
print('\n== kinds'); print('; '.join(kinds))
print('\n== throws/other only pb'); print('\n'.join(l for l in ao if l not in bo))
print('\n== throws/other only pz'); print('\n'.join(l for l in bo if l not in ao))
