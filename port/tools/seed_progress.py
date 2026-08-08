#!/usr/bin/env python3
"""seed_progress.py — write an encrypted `highscores.lua` that unlocks an episode.

WHY THIS EXISTS
---------------
R704v measured paging inside Poached Eggs at ~5 asset opens per page turn, against 142 for a screen
re-entry — i.e. the owner's exact gesture is NOT the re-load burst. But that was measured on an
**empty profile**: the grid read 0/189 with every tile but the first padlocked, while the owner's
phone has real progress. A page of unlocked tiles carrying stars and scores may cost more than a
page of padlocks, and until that is tested the negative result has a hole in it.

Seeding progress was written off long ago as "blocked by an encrypted save" (R136ar). That is no
longer true: the saves key is recovered and the container is now understood.

THE SAVE FORMAT, which is simpler than the asset format and must not be confused with it
------------------------------------------------------------------------------------------
    AES-256-CBC, key 44iUY5aTrlaYoet9lapRlaK1Ehlec5i0, all-zero IV, PKCS#7  ->  PLAIN LUA SOURCE

**No LZMA wrapper** — that is assets only. A save is a Lua chunk that assigns globals, e.g. the
stock `highscores.lua` is exactly `openGoldenEggLevels = { LevelGE_7 = { ... } }`. This also explains
the R703 guard's premise: an empty table encrypts to exactly one 16-byte block.

WHAT UNLOCKS A LEVEL, read from settingsWrapper:isLevelOpen (main#141)
----------------------------------------------------------------------
    settings['lastOpenLevelLP'..episode] >= level.index_in_episode      -- or
    level.index_in_episode == 1 and not level.starsRequired             -- or
    not level.starsRequired and highscores[findPreviousLevel(level).name].completed  -- or
    highscores[level.name].completed

The last clause is the one used here: it needs no episode key (which the settings route would, and
`lastOpenLevelLP*` keys in a real save are `Tutorial` and `MLEXTRA`, so the Poached Eggs spelling
would have to be guessed). `highscores[name]` also carries the score, which is what draws the stars.

The table shape comes from highscore_utils.initializeHighscoresForLevel:
    highscores[name] = { score = N, legitScore = N, powerUpScore = N }
plus `completed`, which isLevelOpen reads.
"""
import subprocess, sys
from pathlib import Path

KEY_SAVES = "44iUY5aTrlaYoet9lapRlaK1Ehlec5i0"

def encrypt_save(text: bytes, key=KEY_SAVES) -> bytes:
    pad = 16 - (len(text) % 16)              # PKCS#7, always 1..16
    data = text + bytes([pad]) * pad
    r = subprocess.run(["openssl", "enc", "-e", "-aes-256-cbc", "-K", key.encode().hex(),
                        "-iv", "00" * 16, "-nopad"], input=data, capture_output=True)
    return r.stdout

def decrypt_save(blob: bytes, key=KEY_SAVES) -> bytes:
    r = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-K", key.encode().hex(),
                        "-iv", "00" * 16, "-nopad"], input=blob, capture_output=True)
    d = r.stdout
    pad = d[-1] if d else 0
    return d[:-pad] if 1 <= pad <= 16 else d

def seed_settings(stock: Path, out: Path, last_index: int) -> int:
    """Append `lastOpenLevelLP<Episode> = N` to a REAL settings.lua, preserving everything else.

    WHY SEVERAL SPELLINGS AT ONCE, WHICH LOOKS SLOPPY AND IS NOT
    ------------------------------------------------------------
    `isLevelOpen`'s FIRST clause unlocks by index and bypasses the star gate entirely:
        settings['lastOpenLevelLP'..level.episode] >= level.index_in_episode
    It needs `level.episode`. A real save shows two spellings — `lastOpenLevelLPTutorial` and
    `lastOpenLevelLPMLEXTRA` — matching the named keys in `episodes.lua` (`Tutorial`, `MLEXTRA`,
    `FARM`, `DINO`, `G`, …). But the NUMBERED episodes are not among those nine keys, so Poached
    Eggs' spelling is not recoverable from that table without more static work.

    An unknown settings key is inert — the game reads the one it wants and ignores the rest — so
    writing every plausible spelling costs one run and settles it, where guessing one at a time
    costs a run per guess. The log then says which spelling took by whether the grid unlocked.

    The stock file is EXTENDED rather than replaced: settings.lua carries ~40 keys of real state
    (installation ids, theme, tutorial flags), and substituting a hand-written one would change many
    variables at once and make any result unreadable.
    """
    plain = decrypt_save(stock.read_bytes())
    cands = ["1", "PoachedEggs", "1_PoachedEggs", "EP1", "Ep1", "pack1", "packPoachedEggs", "01"]
    add = ["", "-- seeded by port/tools/seed_progress.py (R704z): unlock by index, bypassing stars"]
    for c in cands:
        add.append(f"lastOpenLevelLP{c} = {last_index}")
    text = plain + ("\n".join(add) + "\n").encode()
    blob = encrypt_save(text)
    if decrypt_save(blob) != text:
        print("ROUND-TRIP FAILED on settings — refusing to write"); return 1
    out.write_bytes(blob)
    print(f"  settings: {len(plain)} B + {len(cands)} candidate key(s) -> {len(text)} B plain, "
          f"{len(blob)} B encrypted; round-trip verified")
    print(f"  candidates: {', '.join('lastOpenLevelLP'+c for c in cands)}")
    return 0

def main():
    if sys.argv[1] == "--settings":
        # seed_progress.py --settings <stock-settings.lua> <out> [last_index]
        return seed_settings(Path(sys.argv[2]), Path(sys.argv[3]),
                             int(sys.argv[4]) if len(sys.argv) > 4 else 99)
    levels_dir, out = Path(sys.argv[1]), Path(sys.argv[2])
    score = int(sys.argv[3]) if len(sys.argv) > 3 else 100000
    names = sorted((f.stem for f in levels_dir.glob("*.lua")),
                   key=lambda n: int(n[5:]) if n[5:].isdigit() else 0)
    if not names:
        print(f"no levels under {levels_dir}"); return 1

    L = ["-- seeded by port/tools/seed_progress.py — see that file for the format and the warrant",
         "openGoldenEggLevels = {",
         "    LevelGE_7 = { unlocked = false, opened = false, },",
         "}",
         "highscores = {"]
    for n in names:
        L.append(f"    {n} = {{ score = {score}, legitScore = {score}, "
                 f"powerUpScore = 0, completed = true, }},")
    L.append("}")
    text = ("\n".join(L) + "\n").encode()

    blob = encrypt_save(text)
    # ROUND-TRIP BEFORE WRITING: a save the game cannot decrypt is indistinguishable from a game that
    # simply ignored the seed, and would be read as "seeding does not work".
    back = decrypt_save(blob)
    if back != text:
        print("ROUND-TRIP FAILED — refusing to write"); return 1
    out.write_bytes(blob)
    print(f"  seeded {len(names)} level(s) from {levels_dir.name} at score {score}")
    print(f"  wrote {out} ({len(text)} B plain -> {len(blob)} B encrypted); round-trip verified")
    return 0

if __name__ == "__main__":
    sys.exit(main())
