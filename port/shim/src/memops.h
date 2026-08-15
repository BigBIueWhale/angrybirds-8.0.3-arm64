/* memops.h — the ONE guest-memory / regfile interface (Audit 09 "mem-ops").
 *
 * Every module in the mode-agnostic core reaches guest memory and guest
 * registers ONLY through this vtable. In production it is backed by
 * uc_mem_read/write + uc_reg_read/write; in host unit tests by a flat buffer +
 * a register array. This decoupling is what lets the SHIM_TEST scaffolding be
 * DELETED rather than #ifdef'd (Audit 09, "kill the dual-mode"): the allocator,
 * marshaller, formatter, UTF codec and handle table are pure logic over this
 * interface and are validated on x86 with no arm64 runtime.
 *
 * All guest addresses are 32-bit (the guest is LP32). Little-endian both sides. */
#ifndef ABSHIM_MEMOPS_H
#define ABSHIM_MEMOPS_H
#include <stdint.h>
#include <string.h>

typedef struct guest_mem {
    /* copy n bytes guest[gaddr..gaddr+n) -> host dst */
    void     (*read )(struct guest_mem *m, void *dst, uint32_t gaddr, uint32_t n);
    /* copy n bytes host src -> guest[gaddr..gaddr+n) */
    void     (*write)(struct guest_mem *m, uint32_t gaddr, const void *src, uint32_t n);
    /* guest core register i (r0..r15) */
    uint32_t (*reg_get)(struct guest_mem *m, int i);
    void     (*reg_set)(struct guest_mem *m, int i, uint32_t v);
    void     *ctx;   /* backend state (uc_engine* in prod, buffer in tests) */
#ifdef ABSHIM_FLATMEM
    uint8_t  *flat;         /* host base of a contiguous guest window, or NULL */
    uint32_t  flat_base;    /* guest address that `flat` maps */
    uint32_t  flat_size;    /* bytes covered */
#endif
} guest_mem;

/* Width helpers — the only vocabulary the core needs on top of read/write. */
/* R775ek: ABSHIM_FLATMEM — OPTIONAL direct-load fast path, measured before it is designed further.
 * R775ej found the shim's free() (2.14 us, R773n) cannot be galloc's ALGORITHM: the same logic runs
 * at ~62 ns/pair on a host harness. What differs is that every galloc header touch goes through
 * `m->read` — an INDIRECT CALL per 4 bytes. Production already backs the DATA regions with host
 * memory (ABSHIM_HOSTMEM, uc_mem_map_ptr, cpu.c:91), so for those regions a flat host pointer
 * exists and the call is avoidable. This is the experiment, not the shipped design: it falls back to
 * the vtable whenever the address is outside the flat window, so behaviour is identical either way. */
#ifdef ABSHIM_FLATMEM
static inline uint32_t gm_rd32(guest_mem *m, uint32_t a){
    if (m->flat && (uint32_t)(a - m->flat_base) < m->flat_size){
        uint32_t v; memcpy(&v, m->flat + (a - m->flat_base), 4); return v; }
    uint32_t v; m->read(m,&v,a,4); return v; }
static inline void     gm_wr32(guest_mem *m, uint32_t a, uint32_t v){
    if (m->flat && (uint32_t)(a - m->flat_base) < m->flat_size){
        memcpy(m->flat + (a - m->flat_base), &v, 4); return; }
    m->write(m,a,&v,4); }
#else
static inline uint32_t gm_rd32(guest_mem *m, uint32_t a){ uint32_t v; m->read(m,&v,a,4); return v; }
static inline void     gm_wr32(guest_mem *m, uint32_t a, uint32_t v){ m->write(m,a,&v,4); }
#endif
static inline uint16_t gm_rd16(guest_mem *m, uint32_t a){ uint16_t v; m->read(m,&v,a,2); return v; }
static inline void     gm_wr16(guest_mem *m, uint32_t a, uint16_t v){ m->write(m,a,&v,2); }
static inline uint8_t  gm_rd8 (guest_mem *m, uint32_t a){ uint8_t  v; m->read(m,&v,a,1); return v; }
static inline void     gm_wr8 (guest_mem *m, uint32_t a, uint8_t  v){ m->write(m,a,&v,1); }

#endif /* ABSHIM_MEMOPS_H */
