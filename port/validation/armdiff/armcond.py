"""
Conditional execution for the silicon corpora (R698).

WHY THIS EXISTS
---------------
ARM predicates EVERY instruction, and the guest leans on it heavily: 19.07% of the decoded
instructions in `libengine32.so` carry a condition other than AL -- 446,128 of 2,339,521, spread
across all fourteen codes (measured by disassembling the shipped payload; `beq` alone appears
110,295 times). The three corpora were built AL-only, so predication had never been compared
against silicon at all -- including the case that matters most, "condition false, therefore do
nothing", where a wrong answer means the emulator performs work the hardware skips.

WHY PATCHING THE TOP NIBBLE IS EXACT, NOT A HACK
------------------------------------------------
In every A32 encoding these generators emit, bits 31:28 ARE the condition field. Replacing them
predicates the SAME instruction rather than forming a different one, which is why this can be
applied uniformly after encoding -- including to the load/store corpus, whose words come back
from the assembler rather than from a hand-written encoder.

0xF is never produced. That value is not "always" -- it is the unconditional-instruction space
(BLX immediate, PLD, DMB, ...), where the rest of the encoding means something else entirely.
Emitting it would silently generate a different instruction from the one the mnemonic claims.
"""

COND_NAMES = ["eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc",
              "hi", "ls", "ge", "lt", "gt", "le"]

AL = 14


def apply_cond(rng, word, mnem):
    """Return (word, mnemonic) with a random condition applied.

    AL is one of fifteen outcomes, so most cases end up predicated -- deliberately heavier than
    the guest's own 19%, because the point is to stress the path rather than to imitate the
    workload. Input flags are randomised independently, so both the taken and the not-taken side
    of each condition get exercised.
    """
    c = rng.randint(0, AL)
    word = (word & 0x0FFFFFFF) | (c << 28)
    if c != AL:
        parts = mnem.split(None, 1)
        parts[0] += COND_NAMES[c]
        mnem = " ".join(parts)
    return word, mnem
