#!/usr/bin/env python3
"""inject_touch.py -- synthesise multi-touch gestures the `adb input` command cannot express.

    python3 port/tools/inject_touch.py pan   <x1> <y1> <x2> <y2> [steps] > ev.bin
    python3 port/tools/inject_touch.py pinch <cx> <cy> <r_from> <r_to> [steps] > ev.bin

    adb push ev.bin /data/local/tmp/ && adb shell 'cat /data/local/tmp/ev.bin >/dev/input/event4'

WHY THIS EXISTS (R753)
----------------------
Bug #11 -- the owner's "Poached Eggs 3-1 is not zoom-outable" -- came down to ONE measurement:
can the whole level be brought into view at once? That needs a PINCH, and `adb shell input` has
no pinch verb: its grammar is tap/swipe/roll/text/keyevent, all single-pointer.

For several findings this record asserted the measurement was therefore "human-only, `sendevent`
is denied on this production device". **That was never checked, and it is false.** On the A56:

    uid=2000(shell) ... groups=...,1004(input),...
    crw-rw---- 1 system input 13, 68 /dev/input/event4   <- "sec_touchscreen", ABS_MT_SLOT max 9

shell is IN group `input`, the node is group-writable, and the digitiser advertises ten slots.
The gesture was injectable the whole time. An unverified impossibility claim had closed a bug.

WHY RAW BYTES AND NOT `sendevent`
---------------------------------
`sendevent` forks once per event. A two-finger pinch is ~6 events per step per finger; at 40 steps
that is ~500 processes and the gesture stretches over seconds -- long enough that the app sees a
slow drift rather than a pinch. Writing the packed `input_event` stream to the node in one `cat`
delivers the whole gesture at kernel speed.

    struct input_event { __kernel_ulong_t tv_sec, tv_usec; __u16 type, code; __s32 value; }

On this arm64 kernel that is 8+8+2+2+4 = 24 bytes; timestamps may be zero (the kernel restamps).

COORDINATES
-----------
Arguments are in SCREENSHOT space -- the 2340x1080 landscape frame `screencap` returns -- because
that is the space every other measurement in this project is recorded in. The digitiser reports in
PANEL space (X 0..1079, Y 0..2339, i.e. portrait) and the display is ROTATION_90, so this file
converts. The direction of the 90-degree rotation is NOT assumed: `pan` is the calibration gesture,
and R753 fixed the mapping by injecting one and reading which way the scene moved.
"""
import struct
import sys

RAW_W, RAW_H = 1080, 2340          # panel space, from `getevent -pl /dev/input/event4`
SCR_W, SCR_H = 2340, 1080          # landscape screenshot space

EV_SYN, EV_KEY, EV_ABS = 0x00, 0x01, 0x03
SYN_REPORT = 0x00
BTN_TOUCH, BTN_TOOL_FINGER = 0x14a, 0x145
ABS_MT_SLOT, ABS_MT_TOUCH_MAJOR = 0x2f, 0x30
ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TRACKING_ID = 0x35, 0x36, 0x39


def to_raw(sx, sy):
    """screenshot (landscape 2340x1080) -> panel (portrait 1080x2340), ROTATION_90.

    Calibrated in R753, not derived from the framework's rotation tables: a one-finger pan was
    injected under this mapping and the scene moved the way the same gesture moves it through
    `adb input swipe`. The 180-degree-opposite mapping would have panned the other way.
    """
    sx = max(0, min(SCR_W - 1, int(sx)))
    sy = max(0, min(SCR_H - 1, int(sy)))
    return RAW_W - 1 - sy, sx


class Stream:
    def __init__(self):
        self.b = bytearray()

    def ev(self, t, c, v):
        self.b += struct.pack('<QQHHi', 0, 0, t, c, v)

    def syn(self):
        self.ev(EV_SYN, SYN_REPORT, 0)

    def down(self, slot, tid, sx, sy, first):
        rx, ry = to_raw(sx, sy)
        self.ev(EV_ABS, ABS_MT_SLOT, slot)
        self.ev(EV_ABS, ABS_MT_TRACKING_ID, tid)
        self.ev(EV_ABS, ABS_MT_TOUCH_MAJOR, 24)
        self.ev(EV_ABS, ABS_MT_POSITION_X, rx)
        self.ev(EV_ABS, ABS_MT_POSITION_Y, ry)
        if first:
            self.ev(EV_KEY, BTN_TOUCH, 1)
            self.ev(EV_KEY, BTN_TOOL_FINGER, 1)

    def move(self, slot, sx, sy):
        rx, ry = to_raw(sx, sy)
        self.ev(EV_ABS, ABS_MT_SLOT, slot)
        self.ev(EV_ABS, ABS_MT_POSITION_X, rx)
        self.ev(EV_ABS, ABS_MT_POSITION_Y, ry)

    def up(self, slot, last):
        self.ev(EV_ABS, ABS_MT_SLOT, slot)
        self.ev(EV_ABS, ABS_MT_TRACKING_ID, -1)
        if last:
            self.ev(EV_KEY, BTN_TOUCH, 0)
            self.ev(EV_KEY, BTN_TOOL_FINGER, 0)


def lerp(a, b, t):
    return a + (b - a) * t


def pan(x1, y1, x2, y2, steps):
    s = Stream()
    s.down(0, 100, x1, y1, True)
    s.syn()
    for i in range(1, steps + 1):
        t = i / steps
        s.move(0, lerp(x1, x2, t), lerp(y1, y2, t))
        s.syn()
    s.up(0, True)
    s.syn()
    return s.b


def pinch(cx, cy, r_from, r_to, steps):
    """Two fingers on a horizontal axis through (cx,cy), moving from r_from to r_to apart.

    r_to < r_from is a pinch-IN (the zoom-OUT gesture); r_to > r_from spreads.
    """
    s = Stream()
    s.down(0, 100, cx - r_from, cy, True)
    s.down(1, 101, cx + r_from, cy, False)
    s.syn()
    for i in range(1, steps + 1):
        r = lerp(r_from, r_to, i / steps)
        s.move(0, cx - r, cy)
        s.move(1, cx + r, cy)
        s.syn()
    s.up(1, False)
    s.up(0, True)
    s.syn()
    return s.b


def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    cmd = sys.argv[1]
    a = [float(v) for v in sys.argv[2:]]
    if cmd == 'pan' and len(a) >= 4:
        blob = pan(a[0], a[1], a[2], a[3], int(a[4]) if len(a) > 4 else 24)
    elif cmd == 'pinch' and len(a) >= 4:
        blob = pinch(a[0], a[1], a[2], a[3], int(a[4]) if len(a) > 4 else 40)
    else:
        print(__doc__, file=sys.stderr)
        return 2
    sys.stdout.buffer.write(blob)
    print(f"{len(blob)} bytes, {len(blob)//24} events", file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
