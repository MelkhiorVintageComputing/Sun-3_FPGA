#!/usr/bin/env python3
"""Render the GX's screen from a tb_sun3 dump (GX=1, +fb_dump: gx.mem).

    tools/gxshot.py [RUNDIR | gx.mem] [-o OUT.png]

The mix is the one gx_scanout makes (Inputs/SunGXEngine/doc/
porting-sun3fpga.md 6.3): with P the VRAM byte and A, B the cursor planes'
bits there, OL = {B & command[1], A & command[0]}; OL != 0 shows overlay
colour OL, otherwise palette[P & read mask], or overlay colour 0 with the
command's RAM enable (bit 6) clear.  Black everywhere while HCMISC.VIDEO
(bit 10) is clear.  The cursor is 32x32 at CURSOR_XY (X 31:16, Y 15:0,
signed), row r's bit 31 its leftmost pixel.  VRAM is in DDR3 order (32-bit
big-endian words), a byte a pixel, 1152 bytes a line.

This is a model of the screen, for looking at a simulated boot; the RTL's
own scan-out is checked pixel by pixel by `make -C sim gxscanout'.
Writes a PPM, or a PNG if PIL is there.
"""
import glob
import os
import sys

W, H = 1152, 900


def s16(v):
    return v - 0x10000 if v & 0x8000 else v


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
    hdr = sect['command'][0].split()
    state = dict(command=int(hdr[0], 16), read_mask=int(hdr[1], 16),
                 hcmisc=int(hdr[2], 16), cursor_xy=int(hdr[3], 16))
    pal = [int(x, 16) for x in sect['palette']]
    ovl = [int(x, 16) for x in sect['overlay']]
    cur = [int(x, 16) for x in sect['cursor']]
    vram = b''.join(int(x, 16).to_bytes(4, 'big') for x in sect['vram'])
    return state, pal, ovl, cur[:32], cur[32:], vram


def render(state, pal, ovl, cur_a, cur_b, vram):
    out = bytearray(W * H * 3)
    if not (state['hcmisc'] >> 10) & 1:
        return out
    cmd, rm = state['command'], state['read_mask']
    cx, cy = s16(state['cursor_xy'] >> 16), s16(state['cursor_xy'] & 0xffff)
    for y in range(H):
        for x in range(W):
            a = b = 0
            dx, dy = x - cx, y - cy
            if 0 <= dx < 32 and 0 <= dy < 32:
                a = (cur_a[dy] >> (31 - dx)) & 1
                b = (cur_b[dy] >> (31 - dx)) & 1
            ol = ((b & (cmd >> 1)) & 1) << 1 | (a & cmd & 1)
            if ol:
                rgb = ovl[ol]
            elif not (cmd >> 6) & 1:
                rgb = ovl[0]
            else:
                rgb = pal[vram[y * W + x] & rm]
            o = 3 * (y * W + x)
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
                                              'build', 'sim', 'xsim-*', 'gx.mem')),
                       key=os.path.getmtime)
        if not cands:
            sys.exit('no gx.mem under build/sim: run with GX=1 XSIMARGS="-testplusarg fb_dump"')
        src = cands[-1]
    if os.path.isdir(src):
        src = os.path.join(src, 'gx.mem')
    if out is None:
        out = os.path.join(os.path.dirname(src), 'gx.png')
    state, pal, ovl, cur_a, cur_b, vram = read_dump(src)
    pix = render(state, pal, ovl, cur_a, cur_b, vram)
    try:
        from PIL import Image
        Image.frombytes('RGB', (W, H), bytes(pix)).save(out)
    except ImportError:
        out = os.path.splitext(out)[0] + '.ppm'
        with open(out, 'wb') as f:
            f.write(b'P6 %d %d 255\n' % (W, H) + pix)
    print(f"{src}: HCMISC {state['hcmisc']:08x}, command {state['command']:02x}, "
          f"read mask {state['read_mask']:02x}, cursor {state['cursor_xy']:08x} -> {out}")


if __name__ == '__main__':
    main()
