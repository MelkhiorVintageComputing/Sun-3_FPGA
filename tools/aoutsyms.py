import sys, struct
d = open(sys.argv[1], 'rb').read()
mid, text, data, bss, syms, entry, trs, drs = struct.unpack('>8I', d[:32])
magic = mid & 0xffff
txtoff = 0 if magic == 0o413 else 32
symoff = txtoff + text + data + trs + drs
stroff = symoff + syms
print('# magic %o text %x data %x bss %x entry %x txtoff %x' % (magic, text, data, bss, entry, txtoff))
for i in range(0, syms, 12):
    strx, typ, oth, desc, val = struct.unpack('>IBBhI', d[symoff+i:symoff+i+12])
    e = d.index(b'\0', stroff + strx)
    print('%08x %02x %s' % (val, typ, d[stroff+strx:e].decode('latin1')))
