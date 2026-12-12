# Minimal read-only reader for a SunOS 4 (4.2BSD FFS, big-endian) disk image.
import sys, struct
img = open(sys.argv[1], 'rb')
def rd(off, n): img.seek(off); return img.read(n)
lab = rd(0, 512)
assert struct.unpack('>H', lab[508:510])[0] == 0xDABE
nhead, nsect = struct.unpack('>HH', lab[436:440])
parts = [struct.unpack('>II', lab[444+8*i:452+8*i]) for i in range(8)]
def part_off(p): return parts[p][0] * nhead * nsect * 512
P = 'abcdefgh'.index(sys.argv[2]); base = part_off(P)
sb = rd(base + 8192, 2048)
g = lambda o: struct.unpack('>i', sb[o:o+4])[0]
assert struct.unpack('>I', sb[1372:1376])[0] == 0x011954
iblkno, cgoffset, cgmask, bsize, fsize, frag, inopb, ipg, fpg = g(16), g(24), g(28), g(48), g(52), g(56), g(120), g(184), g(188)
nindir = g(116)
def inode(i):
    cg = i // ipg
    cgstart = fpg * cg + cgoffset * (cg & ~cgmask)
    fr = cgstart + iblkno + ((i % ipg) // inopb) * frag
    return rd(base + fr * fsize + (i % inopb) * 128, 128)
def blocks(ino):
    d = inode(ino)
    size = struct.unpack('>Q', d[8:16])[0]
    db = list(struct.unpack('>12i', d[40:88])); ib = struct.unpack('>3i', d[88:100])
    def ind(b, lvl):
        if b == 0: return []
        ptrs = struct.unpack('>%di' % nindir, rd(base + b * fsize, bsize))
        return list(ptrs) if lvl == 0 else [x for p in ptrs for x in ind(p, lvl - 1)]
    for l in range(3): db += ind(ib[l], l)
    return size, db, struct.unpack('>H', d[0:2])[0]
def readfile(ino):
    size, db, mode = blocks(ino)
    out = bytearray()
    for b in db:
        if len(out) >= size: break
        out += rd(base + b * fsize, bsize) if b else bytes(bsize)
    return bytes(out[:size]), mode
def lookup(path):
    ino = 2
    for comp in [c for c in path.split('/') if c]:
        data, mode = readfile(ino); o = 0; found = None
        while o < len(data):
            dino, rl, nl = struct.unpack('>IHH', data[o:o+8])
            if rl == 0: break
            if dino and data[o+8:o+8+nl].decode('latin1') == comp: found = dino
            o += rl
        if found is None: raise SystemExit('not found: ' + comp)
        ino = found
    return ino
def listdir(ino):
    data, _ = readfile(ino); o = 0
    while o < len(data):
        dino, rl, nl = struct.unpack('>IHH', data[o:o+8])
        if rl == 0: break
        if dino: print(data[o+8:o+8+nl].decode('latin1'))
        o += rl
cmd, path = sys.argv[3], sys.argv[4]
ino = lookup(path)
if cmd == 'ls': listdir(ino)
else:
    data, mode = readfile(ino); open(sys.argv[5], 'wb').write(data); print(len(data), oct(mode))
