import re
src=open('d.pb.js').read()
T=eval(re.search(r'const T = (\[.*?\])',src).group(1))
out=src.split('const T =')[0]
for t in T:
    out+='try{on%s(e=>{require(`${__hooks}/walk.js`).ev("on%s",e);return e.next()})}catch(x){console.log("NOHOOK on%s "+x)}\n'%(t,t,t)
open('hooks/d.pb.js','w').write(out)
