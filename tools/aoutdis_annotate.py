import re,sys
syms={}
for l in open(sys.argv[1]):
    if l.startswith('#'): continue
    p=l.split(None,2)
    if len(p)<3: continue
    syms.setdefault(int(p[0],16),p[2].strip())
out=open(sys.argv[3],'w')
for l in open(sys.argv[2]):
    m=re.match(r'\s*([0-9a-f]+):',l)
    if m and int(m.group(1),16) in syms: out.write('<%s>:\n'%syms[int(m.group(1),16)])
    for m2 in re.finditer(r'0x([0-9a-f]{7,8})',l):
        v=int(m2.group(1),16)
        if v in syms and not l.rstrip().endswith(syms[v]): l=l.rstrip('\n')+'   ; '+syms[v]+'\n'
    out.write(l)
