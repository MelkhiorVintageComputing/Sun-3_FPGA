#!/usr/bin/env python3
"""Render the cg4's screen from a tb_sun3 dump (CG4=1, +fb_dump: cg4.mem).

    tools/cg4shot.py [RUNDIR | cg4.mem] [-o OUT.png]

The mix is the Bt458's, as the 3/60's P4 colour board wires it (CLAUDE.md,
"The cg4"): per pixel OL0 = enable & command[0], OL1 = overlay & enable &
command[1]; OL != 0 shows overlay colour OL, otherwise colour-map entry
(colour & read mask).  Black everywhere while the P4 register's video bit is
off.  OL = 0 with the command's RAM enable (bit 6) clear is overlay colour 0.
The planes are in DDR3 order (32-bit big-endian words): overlay and
enable a bit a pixel, MSB first, 144 bytes a line; colour a byte a pixel,
1152 bytes a line.

This is a model of the screen, for looking at a simulated boot; the RTL's
own scan-out is checked pixel by pixel by `make -C sim cg4scanout'.
Writes a PPM, or a PNG if PIL is there.
"""
import glob
import os
import sys

W, H = 1152, 900


def read_dump(path):
    sect = {}
    cur = None
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith('#'):
                cur = line[1:].split()[0]
                sect[cur] = []
            else:
                sect[cur].append(line)
    hdr = sect['video_on'][0].split()
    state = dict(video_on=int(hdr[0]), read_mask=int(hdr[1], 16),
                 command=int(hdr[2], 16),
                 ovl=[int(x, 16) for x in hdr[3:]])
    if len(state['ovl']) == 3:          # a dump from before overlay colour 0
        state['ovl'].insert(0, 0)
    cmap = [int(x, 16) for x in sect['cmap']]

    def words(name):
        return b''.join(int(x, 16).to_bytes(4, 'big') for x in sect[name])
    return state, cmap, words('enable'), words('overlay'), words('colour')


def render(state, cmap, en, ovl, col):
    out = bytearray(W * H * 3)
    cmd = state['command']
    rm = state['read_mask']
    for y in range(H):
        for x in range(W):
            o = 3 * (y * W + x)
            if not state['video_on']:
                continue
            bit = 7 - (x & 7)
            mi = y * 144 + (x >> 3)
            e = (en[mi] >> bit) & 1
            v = (ovl[mi] >> bit) & 1
            ol = ((v & e & (cmd >> 1)) & 1) << 1 | (e & cmd & 1)
            if ol:
                rgb = state['ovl'][ol]
            elif not (cmd >> 6) & 1:        # RAM enable off: overlay colour 0
                rgb = state['ovl'][0]
            else:
                rgb = cmap[col[y * W + x] & rm]
            out[o:o + 3] = rgb.to_bytes(3, 'big')
    return out


def main():
    args = sys.argv[1:]
    out = None
    if '-o' in args:
        i = args.index('-o')
        out = args[i + 1]
        del args[i:i + 2]
    src = args[0] if args else None
    if src is None:
        cands = sorted(glob.glob(os.path.join(os.path.dirname(__file__), '..',
                                              'build', 'sim', 'xsim-*', 'cg4.mem')),
                       key=os.path.getmtime)
        if not cands:
            sys.exit('no cg4.mem under build/sim: run with CG4=1 XSIMARGS="-testplusarg fb_dump"')
        src = cands[-1]
    if os.path.isdir(src):
        src = os.path.join(src, 'cg4.mem')
    if out is None:
        out = os.path.join(os.path.dirname(src), 'cg4.png')
    state, cmap, en, ovl, col = read_dump(src)
    pix = render(state, cmap, en, ovl, col)
    try:
        from PIL import Image
        Image.frombytes('RGB', (W, H), bytes(pix)).save(out)
    except ImportError:
        out = os.path.splitext(out)[0] + '.ppm'
        with open(out, 'wb') as f:
            f.write(b'P6 %d %d 255\n' % (W, H) + pix)
    print(f"{src}: video {state['video_on']}, command {state['command']:02x}, "
          f"read mask {state['read_mask']:02x} -> {out}")


if __name__ == '__main__':
    main()
