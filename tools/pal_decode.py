#!/usr/bin/env python3
# Decode a PAL16L8 or PAL20R6 JEDEC fuse map into sum-of-products equations.
#
#   tools/pal_decode.py 16l8|20r6 FILE [PIN=NAME ...]
#
# A JEDEC "0" is an intact fuse: the literal is in the product term.  A term
# with every fuse intact is always false and is left out.  Outputs are active
# low ("/NAME = ..." gives when the pin is driven low); registered outputs of
# the 20R6 are shown with ":=".  Used on the 3/60's PALs from sun3arc.org
# (PALs/Sun3_60/): 1590-01 is the DSACK PAL U805, 1588-01 the VIDEO4 PAL U1004.
import sys
kind = sys.argv.pop(1)
if kind == "16l8":
    import re
    cols=[2,1,3,18,4,17,5,16,6,15,7,14,8,13,9,11]
    names={}
    for a in sys.argv[2:]:
        p,n=a.split('='); names[int(p)]=n
    def nm(p): return names.get(p,'p%d'%p)
    txt=open(sys.argv[1]).read()
    f=['1']*2048
    for m in re.finditer(r'L(\d+)\s+([01\s]+)\*',txt):
        s=int(m.group(1)); b=re.sub(r'\s','',m.group(2))
        for i,c in enumerate(b): f[s+i]=c
    def term(row):
        bits=f[row*32:row*32+32]
        if all(b=='0' for b in bits): return None  # all intact: false
        lits=[]
        for c,b in enumerate(bits):
            if b=='0':
                p=cols[c//2]; lits.append(('' if c%2==0 else '!')+nm(p))
        return ' & '.join(lits) if lits else '1'
    for o in range(8):
        pin=19-o
        oe=term(o*8)
        ts=[term(o*8+k) for k in range(1,8)]
        ts=[t for t in ts if t is not None]
        print('pin %d (%s): OE=%s'%(pin,nm(pin),oe))
        print('   /%s = %s'%(nm(pin),' | '.join('('+t+')' for t in ts) if ts else '0'))
else:
    import re
    cols=[2,23,3,22,4,21,5,20,6,19,7,18,8,17,9,16,10,15,11,14]
    names={}
    for a in sys.argv[2:]:
        p,n=a.split('='); names[int(p)]=n
    def nm(p): return names.get(p,'p%d'%p)
    txt=open(sys.argv[1]).read()
    f=['1']*2560
    for m in re.finditer(r'L(\d+)\s+([01\s]+)\*',txt):
        s=int(m.group(1)); b=re.sub(r'\s','',m.group(2))
        for i,c in enumerate(b): f[s+i]=c
    def term(row):
        bits=f[row*40:row*40+40]
        if all(b=='0' for b in bits): return None
        lits=[('' if c%2==0 else '!')+nm(cols[c//2]) for c,b in enumerate(bits) if b=='0']
        return ' & '.join(lits) if lits else '1'
    for o in range(8):
        pin=22-o
        reg = pin not in (22,15)
        ts=[term(o*8+k) for k in range(8)]
        if not reg:
            print('pin %d (%s) comb OE=%s'%(pin,nm(pin),ts[0])); ts=ts[1:]
        else:
            print('pin %d (%s) registered'%(pin,nm(pin)))
        ts=[t for t in ts if t is not None]
        print('   /%s %s %s'%(nm(pin),':=' if reg else '=',' | '.join('('+t+')' for t in ts) if ts else '0'))
