#!/usr/bin/env python3
"""Collapse a ble-probe lita log into Milo accessory-heartbeat plateaus.

Later hardware captures — the 0x0259 heartbeat is six big-endian u16 fields; reading it
as twelve bytes is what kept field 0 invisible through a hardware capture (see
A research note that is not in the public release).
"""
import re, sys

PAT = re.compile(r'^\[ *(\d+)ms\].*u16 \[([0-9, ]+)\]')

def load(path):
    rows = []
    for line in open(path):
        if 'accessory/accessoryData' not in line:
            continue
        m = PAT.match(line)
        if m:
            rows.append((int(m.group(1)), *[int(x) for x in m.group(2).split(',')]))
    return rows

def main(path):
    rows = load(path)
    if not rows:
        print("NO ACCESSORY FRAMES — grinder not linked, or machine not reached.")
        return
    print(f"frames: {len(rows)}   span: {rows[0][0]/1000:.1f}s – {rows[-1][0]/1000:.1f}s")

    print("\n== plateaus (collapsed, time order) ==")
    prev = s = l = None; n = 0
    def flush():
        if prev is not None:
            hi, lo = prev[4] >> 8, prev[4] & 0xFF
            print(f"  {s/1000:6.1f}s–{l/1000:6.1f}s n={n:<4d} "
                  f"f0={prev[0]:4d} f1={prev[1]} f2={prev[2]} f3={prev[3]:3d} "
                  f"f4={prev[4]:<4d}(hi={hi} lo={lo}) f5={prev[5]}")
    for r in rows:
        k = r[1:]
        if k != prev:
            flush(); prev, s, n = k, r[0], 0
        l = r[0]; n += 1
    flush()

    print("\n== field 4 ==")
    print("  distinct (hi,lo):", sorted({(r[5] >> 8, r[5] & 0xFF) for r in rows}))
    both = sum(1 for r in rows if (r[5] >> 8) and (r[5] & 0xFF))
    print(f"  frames with hi!=0 AND lo!=0: {both}  (0 => the bytes never coexist)")

    # Windows where the high byte is set — each is a candidate motor/edit event.
    print("\n== hi-byte windows (candidate motor or edit events) ==")
    inw = False
    for i, r in enumerate(rows):
        hi = r[5] >> 8
        if hi and not inw:
            start, f0start, inw = r[0], r[1], True
        elif not hi and inw:
            prev_r = rows[i-1]
            moved = prev_r[1] != f0start
            print(f"  {start/1000:6.1f}s–{prev_r[0]/1000:6.1f}s "
                  f"({(prev_r[0]-start)/1000:5.1f}s)  f0 {f0start}→{prev_r[1]}"
                  f"{'  [SPACING MOVED]' if moved else '  [spacing unchanged]'}")
            inw = False
    if inw:
        print(f"  {start/1000:6.1f}s–(end)  f0 {f0start}→{rows[-1][1]}")

    print("\n== nonzero low-byte runs ==")
    prev_lo = 0; s2 = None
    for r in rows + [(rows[-1][0]+1, 0, 0, 0, 0, 0, 0)]:
        lo = r[5] & 0xFF if len(r) > 5 else 0
        if lo != prev_lo:
            if prev_lo:
                print(f"  {s2/1000:6.1f}s–{last/1000:6.1f}s  lo={prev_lo}  (f0={lastf0})")
            s2, prev_lo = r[0], lo
        last, lastf0 = r[0], r[1]

if __name__ == '__main__':
    main(sys.argv[1])
