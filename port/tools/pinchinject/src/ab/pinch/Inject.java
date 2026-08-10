package ab.pinch;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;

/**
 * A two-finger pinch that `adb shell input` cannot express and SELinux will not let us fake.
 *
 * WHY THIS EXISTS (R753)
 * ----------------------
 * Bug #11 -- the owner's "Poached Eggs 3-1 is not zoom-outable" -- reduces to one measurement:
 * can the whole level be brought into view at once? That needs a PINCH. `adb shell input` has
 * only tap/swipe/roll/text/keyevent, all single-pointer, so for several findings this record
 * called the measurement "human-only" and closed the bug on that basis.
 *
 * The stated reason was "sendevent is denied on this production device", which had never been
 * checked. Checking it produced a surprise in BOTH directions:
 *
 *   uid=2000(shell) groups=...,1004(input),...        <- shell IS in the input group
 *   crw-rw---- 1 system input /dev/input/event4       <- and the node IS group-writable
 *   $ cp blob /dev/input/event4  ->  Permission denied
 *   $ getenforce                 ->  Enforcing        <- SELinux, not DAC, is the wall
 *
 * So the conclusion held while the reason was wrong. DAC permits the write; the `shell` domain
 * simply has no MAC policy to write an input_device. That kills raw evdev injection for good --
 * see port/tools/inject_touch.py, kept because its evdev encoding is correct and only the
 * delivery is blocked.
 *
 * Instrumentation is a different domain. `UiAutomation.injectInputEvent` is public API, is how
 * every UiAutomator pinch test in existence runs, and works on locked production hardware
 * without root. It takes MotionEvents with arbitrary pointer counts, so a real pinch is
 * expressible. targetPackage is THIS package, not Angry Birds: UiAutomation injects globally
 * into whatever is focused, so we never need to run inside Rovio's process -- which matters,
 * because doing so would require re-signing their APK with our test key.
 *
 * COORDINATES are display space -- the same 2340x1080 landscape frame `screencap` returns --
 * so no rotation conversion is needed here, unlike the evdev path.
 *
 *   am instrument -w -e cx 1170 -e cy 540 -e r0 700 -e r1 150 ab.pinch/ab.pinch.Inject
 *
 * r1 < r0 is a pinch-IN, the zoom-OUT gesture. Defaults pinch in about the screen centre.
 */
public class Inject extends Instrumentation {

    private Bundle args;

    @Override
    public void onCreate(Bundle a) {
        this.args = a;
        start();
    }

    private float arg(String k, float dflt) {
        if (args == null) return dflt;
        String v = args.getString(k);
        if (v == null) return dflt;
        try {
            return Float.parseFloat(v);
        } catch (NumberFormatException e) {
            return dflt;
        }
    }

    @Override
    public void onStart() {
        UiAutomation ui = getUiAutomation();
        if ("pan".equals(args == null ? null : args.getString("mode"))) {
            pan(ui);
            return;
        }
        float cx = arg("cx", 1170f);
        float cy = arg("cy", 540f);
        float r0 = arg("r0", 700f);
        float r1 = arg("r1", 150f);
        int steps = (int) arg("steps", 40f);
        long settle = (long) arg("settle", 250f);

        MotionEvent.PointerProperties[] props = new MotionEvent.PointerProperties[2];
        MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[2];
        for (int i = 0; i < 2; i++) {
            props[i] = new MotionEvent.PointerProperties();
            props[i].id = i;
            props[i].toolType = MotionEvent.TOOL_TYPE_FINGER;
            coords[i] = new MotionEvent.PointerCoords();
            coords[i].pressure = 1f;
            coords[i].size = 1f;
        }

        long down = SystemClock.uptimeMillis();
        place(coords, cx, cy, r0);

        // Finger 0 lands alone, then finger 1 joins: a pinch that starts with both pointers
        // already down is not a gesture any real hand can make, and gesture recognisers that
        // track pointer-count transitions will reject it.
        send(ui, down, down, MotionEvent.ACTION_DOWN, 1, props, coords);
        send(ui, down, SystemClock.uptimeMillis(),
             MotionEvent.ACTION_POINTER_DOWN | (1 << MotionEvent.ACTION_POINTER_INDEX_SHIFT),
             2, props, coords);
        SystemClock.sleep(settle);

        for (int s = 1; s <= steps; s++) {
            float r = r0 + (r1 - r0) * ((float) s / (float) steps);
            place(coords, cx, cy, r);
            send(ui, down, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, 2, props, coords);
            SystemClock.sleep(16);          // ~60 Hz, the rate a real digitiser reports at
        }

        // Hold at full extent before lifting. A camera that eases toward its target needs time
        // to arrive, and lifting immediately would photograph the animation rather than the
        // limit -- which is the entire quantity being measured.
        SystemClock.sleep(settle);
        send(ui, down, SystemClock.uptimeMillis(),
             MotionEvent.ACTION_POINTER_UP | (1 << MotionEvent.ACTION_POINTER_INDEX_SHIFT),
             2, props, coords);
        send(ui, down, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, 1, props, coords);

        Bundle out = new Bundle();
        out.putString("stream", "cx=" + cx + " cy=" + cy + " r " + r0 + " -> " + r1
                                + " in " + steps + " steps");
        finish(Activity.RESULT_OK, out);
    }

    /**
     * Single-finger drag through the SAME UiAutomation path -- the control that makes a null
     * pinch result readable.
     *
     * R753: the zoom-IN control moved nothing. That has two incompatible explanations -- the
     * injected events never reach the game, or they reach it and the game ignores pinch -- and a
     * pinch experiment cannot distinguish them. A pan can: `adb shell input swipe` is already
     * PROVEN to pan this game (R752 revealed Level53's castle that way). So if a pan injected
     * here also pans, injection works and a dead pinch is the game's own behaviour; if it does
     * not, the instrument is broken and every pinch result is void.
     */
    private void pan(UiAutomation ui) {
        float x1 = arg("x1", 1800f), y1 = arg("y1", 540f);
        float x2 = arg("x2", 400f),  y2 = arg("y2", 540f);
        int steps = (int) arg("steps", 30f);

        MotionEvent.PointerProperties[] props = new MotionEvent.PointerProperties[1];
        props[0] = new MotionEvent.PointerProperties();
        props[0].id = 0;
        props[0].toolType = MotionEvent.TOOL_TYPE_FINGER;
        MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[1];
        coords[0] = new MotionEvent.PointerCoords();
        coords[0].pressure = 1f;
        coords[0].size = 1f;
        coords[0].x = x1;
        coords[0].y = y1;

        long down = SystemClock.uptimeMillis();
        send(ui, down, down, MotionEvent.ACTION_DOWN, 1, props, coords);
        for (int s = 1; s <= steps; s++) {
            float t = (float) s / (float) steps;
            coords[0].x = x1 + (x2 - x1) * t;
            coords[0].y = y1 + (y2 - y1) * t;
            send(ui, down, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, 1, props, coords);
            SystemClock.sleep(16);
        }
        send(ui, down, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, 1, props, coords);

        Bundle out = new Bundle();
        out.putString("stream", "pan " + x1 + "," + y1 + " -> " + x2 + "," + y2);
        finish(Activity.RESULT_OK, out);
    }

    private static void place(MotionEvent.PointerCoords[] c, float cx, float cy, float r) {
        c[0].x = cx - r;
        c[0].y = cy;
        c[1].x = cx + r;
        c[1].y = cy;
    }

    private void send(UiAutomation ui, long down, long when, int action, int n,
                      MotionEvent.PointerProperties[] props, MotionEvent.PointerCoords[] coords) {
        MotionEvent.PointerProperties[] p = new MotionEvent.PointerProperties[n];
        MotionEvent.PointerCoords[] c = new MotionEvent.PointerCoords[n];
        System.arraycopy(props, 0, p, 0, n);
        System.arraycopy(coords, 0, c, 0, n);
        MotionEvent ev = MotionEvent.obtain(down, when, action, n, p, c,
                                            0, 0, 1f, 1f, 0, 0,
                                            InputDevice.SOURCE_TOUCHSCREEN, 0);
        // Without an explicit touchscreen source the event is dropped as coming from an
        // unknown device -- silently, with the gesture simply never arriving.
        ui.injectInputEvent(ev, true);
        ev.recycle();
    }
}
