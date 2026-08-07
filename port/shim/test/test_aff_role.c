/* aff_role_test.c — the thread-role rule must survive the failure that made it necessary.
 *
 * R693. The defect it guards was MEASURED, not imagined: on the A56 the GL/render thread dispatched
 * `nativeMixData` once before its first render, and the old first-dispatch latch tagged it AUDIO for
 * ever. Case "render thread that pumped the mixer once first" IS that thread. If this ever answers
 * MIX again, every affinity A/B built on it is measuring the wrong thread.
 */
#include <stdio.h>
#include "aff_role.h"

/* What the shim did BEFORE R693: whichever method arrived first won, permanently. */
static int decide_old(int first_was_mix) { return first_was_mix ? ABSHIM_ROLE_MIX : ABSHIM_ROLE_GL; }
static const char *nm(int r) { return r == ABSHIM_ROLE_MIX ? "MIX" : r == ABSHIM_ROLE_GL ? "GL" : "none"; }

int main(void)
{
    static const struct { const char *desc; unsigned mix, gl; int first_mix, want; } t[] = {
        { "render thread that pumped the mixer once first", 1, 63, 1, ABSHIM_ROLE_GL   },
        { "real mixer thread",                             64,  0, 1, ABSHIM_ROLE_MIX  },
        { "real render thread",                             0, 64, 0, ABSHIM_ROLE_GL   },
        { "render-dominant 10 vs 54",                      10, 54, 1, ABSHIM_ROLE_GL   },
        { "genuinely mixed 40 vs 24 (inside the margin)",  40, 24, 1, ABSHIM_ROLE_NONE },
        { "too few samples to tell",                        5,  3, 1, ABSHIM_ROLE_NONE },
        { "exactly at the evidence floor, all mixer",       64, 0, 1, ABSHIM_ROLE_MIX  },
        { "one under the floor is still undecided",        32, 31, 1, ABSHIM_ROLE_NONE },
    };
    int bad = 0, differs = 0;
    for (unsigned i = 0; i < sizeof t / sizeof *t; i++) {
        const int got = abshim_role_decide(t[i].mix, t[i].gl);
        const int old = decide_old(t[i].first_mix);
        if (got != t[i].want) {
            printf("  FAIL %-46s mix=%u gl=%u -> %s, want %s\n",
                   t[i].desc, t[i].mix, t[i].gl, nm(got), nm(t[i].want));
            bad++;
        }
        if (got != old) differs++;
    }
    /* The rule must actually DIFFER from the broken one, or this test proves nothing: a refactor that
     * silently restored first-dispatch latching would pass every case above on its own. */
    if (differs == 0) {
        printf("  FAIL the new rule agrees with the OLD one everywhere — the defect is back\n");
        bad++;
    }
    printf("  aff_role: %u case(s), %d failure(s), %d case(s) where the old rule was wrong\n",
           (unsigned)(sizeof t / sizeof *t), bad, differs);
    return bad != 0;
}
