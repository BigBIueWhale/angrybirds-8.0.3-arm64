/* aff_role.h — decide a thread's role from DISPATCH EVIDENCE, not from whichever JNI method it
 * happened to enter FIRST.
 *
 * R693. Measured on the A56 (R691): the GL/render thread calls `nativeMixData` about 160 ms BEFORE
 * its first render. The old rule latched a thread's role on its first dispatch, so the render thread
 * was tagged AUDIO for ever and never reached the is_gl branch — AUDIOCORE pinned the RENDER thread
 * ONTO the fastest core (while the record credited "the mixer moved"), and BIGCORE pinned it OFF,
 * the reverse of its intent. Both recorded pinning numbers were taken through that defect.
 *
 * A thread that genuinely does BOTH is deliberately left undecided: mis-pinning is worse than not
 * pinning, because an unpinned thread is a NULL result while a mis-pinned one is a wrong attribution
 * that looks like a finding.
 *
 * Pure integer logic over two counters, so it is unit-testable on the host with no arm64 runtime. */
#ifndef ABSHIM_AFF_ROLE_H
#define ABSHIM_AFF_ROLE_H

enum { ABSHIM_ROLE_NONE = 0, ABSHIM_ROLE_MIX = 1, ABSHIM_ROLE_GL = 2 };

/* Enough dispatches that a thread has shown its hand; ~2 s of play at 30 fps. */
#define ABSHIM_ROLE_MIN_EVIDENCE 64u
/* One role must lead the other by this factor before we act on it. */
#define ABSHIM_ROLE_MARGIN 2u

static inline int abshim_role_decide(unsigned n_mix, unsigned n_gl)
{
    const unsigned tot = n_mix + n_gl;
    if (tot < ABSHIM_ROLE_MIN_EVIDENCE) return ABSHIM_ROLE_NONE;
    if (n_mix >= ABSHIM_ROLE_MARGIN * n_gl)  return ABSHIM_ROLE_MIX;
    if (n_gl  >= ABSHIM_ROLE_MARGIN * n_mix) return ABSHIM_ROLE_GL;
    return ABSHIM_ROLE_NONE;
}
#endif
