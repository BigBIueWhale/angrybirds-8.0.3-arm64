/* infverify.h — see infverify.c. Differential shadow of the guest's zlib inflate(), OBSERVATION ONLY. */
#ifndef ABSHIM_INFVERIFY_H
#define ABSHIM_INFVERIFY_H
#include <stdint.h>

/* Run the shadow for one guest inflate() call. Returns 1 if a comparison is now pending for `strm`,
 * 0 if declined (unknown stream, table full, desynced, or allocation failure — never a silent pass). */
int  abshim_iv_run(uint32_t strm, uint32_t state, uint32_t guest_total_in, int flush,
                   const unsigned char *in, uint32_t in_len,
                   uint32_t out_cap, unsigned char **out_buf,
                   uint32_t *out_len, int *zret);

/* Compare the guest's result against the pending shadow. 1 = agree, -1 = MISMATCH (stream is marked
 * desynced and no longer compared), 0 = nothing pending for this stream. */
int  abshim_iv_check(uint32_t strm, int guest_ret,
                     const unsigned char *guest_out, uint32_t guest_len);

/* For a SKIP build: what to write back into the guest z_stream for the pending call. 1 = available. */
int  abshim_iv_last(uint32_t strm, uint32_t *consumed, uint32_t *produced,
                    uint32_t *adler, int *zret);

/* R775ne: the caller is about to let the GUEST run a call the shadow will not see. Kills the stream,
 * because a shadow that misses input decodes every later call from a stale position. */
void abshim_iv_gap(uint32_t strm);

/* R775nd/ne: streams given up on — format guess unretryable, joined mid-stream, or a missed call. */
unsigned long abshim_iv_ambiguous(void);
unsigned long abshim_iv_joinmid(void);
unsigned long abshim_iv_gaps(void);
unsigned long abshim_iv_drift(void);

void abshim_iv_stats(unsigned long *calls, unsigned long *agree, unsigned long *mismatch,
                     unsigned long *declined, unsigned long *desync, unsigned long *reinit,
                     unsigned long *rawstreams);
#endif
