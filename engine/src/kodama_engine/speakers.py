"""Optional manual check of the lines whose voice may not match their character.

You don't need this: `prepare` settles these lines automatically (speaker_resolve.py).
Use it only to override an automatic decision by ear.

For each line flagged by the Colab worker (report.json -> speaker_disagreements) it prints
the line and both guesses, plays the original Japanese clip and 3 s of each candidate's
voice reference (afplay), and asks:

  [1] Gemini's guess   [2] the audio's guess   [3] type a name   [r] replay   [s] skip   [q] quit

Your choices are saved as "character" overrides in work/clips/<clip>/overrides.json right
away (quitting keeps them) and remembered in speaker_review.json, so a second run only shows
lines you have not decided yet (--all shows every flagged line again). Run
`uv run prepare --full` afterwards: only lines whose character changed get a new voice.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from .clips import WORK, clip_dir

SAMPLE_S = 3.0


def norm(t: str) -> str:
    return re.sub(r"\s+", " ", t).strip().lower()


def mmss(t: float) -> str:
    return f"{int(t // 60):02d}:{t % 60:04.1f}"


def newest_clip() -> str | None:
    reps = sorted((WORK / "clips").glob("*/results/report.json"), key=lambda p: p.stat().st_mtime)
    return reps[-1].parents[1].name if reps else None


class Player:
    def __init__(self, enabled: bool):
        self.enabled = enabled and shutil.which("afplay") is not None
        self.tmp = Path(tempfile.mkdtemp(prefix="speakers_"))
        if enabled and not self.enabled:
            print("(afplay not found: audio is not played)")

    def play(self, src: Path, start: float, dur: float, label: str) -> None:
        if not self.enabled or not src.exists():
            print(f"   ({label}: no audio)")
            return
        out = self.tmp / "play.wav"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{max(0.0, start):.3f}", "-t", f"{dur:.3f}", "-i", str(src),
                        "-ac", "2", str(out)], check=True)
        print(f"   > {label}")
        try:
            subprocess.run(["afplay", str(out)], check=False)
        except KeyboardInterrupt:  # Ctrl-C stops the sound, not the review
            print()


def save_override(path: Path, lines: list[dict], line: dict, character: str) -> None:
    """Add/update a {"match", "occurrence", "character"} rule for this line."""
    data = json.loads(path.read_text()) if path.exists() else {"lines": []}
    same = [l for l in lines if norm(l["sub_text"]) == norm(line["sub_text"])]
    occ = next(k for k, l in enumerate(same, 1) if l["id"] == line["id"])
    rule = {"match": line["sub_text"]} | ({"occurrence": occ} if len(same) > 1 else {})
    for r in data["lines"]:
        if "match" in r and norm(r["match"]) == norm(line["sub_text"]) and r.get("occurrence") == rule.get("occurrence"):
            r["character"] = character
            break
    else:
        data["lines"].append({**rule, "character": character})
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")


def main() -> None:
    ap = argparse.ArgumentParser(prog="speakers", description=__doc__.split("\n\n")[0])
    ap.add_argument("--clip", help="clip id (default: the clip with the newest results)")
    ap.add_argument("--all", action="store_true", help="also show lines you already decided")
    ap.add_argument("--no-play", action="store_true", help="don't play audio")
    args = ap.parse_args()
    cid = args.clip or newest_clip()
    if not cid:
        sys.exit("No results yet: run `uv run assemble` first.")
    cdir = clip_dir(cid)
    res = cdir / "results"
    rep_p = res / "report.json"
    if not rep_p.exists():
        sys.exit(f"{rep_p} not found: run `uv run assemble` for {cid} first.")
    rep = json.loads(rep_p.read_text())
    lines = rep["lines"]
    by_id = {l["id"]: l for l in lines}
    banks = {s["speaker"]: res / s["bank"]["file"] for s in rep.get("speakers", []) if s.get("bank")}
    cast = sorted({l["character"] for l in lines if l.get("character") and not l.get("skip")})
    audio = cdir / "job" / "clip_audio.flac"
    t0 = float(rep.get("start") or 0.0)
    auto_p = cdir / "speaker_decisions.json"
    auto = json.loads(auto_p.read_text()) if auto_p.exists() else {}
    review_p = cdir / "speaker_review.json"
    review = json.loads(review_p.read_text()) if review_p.exists() else {}
    flags = [d for d in rep.get("speaker_disagreements", []) if d["line"] in by_id]
    todo = [d for d in flags if args.all or str(d["line"]) not in review]
    print(f"{cid}: {len(flags)} line(s) may have the wrong speaker; {len(todo)} to review "
          f"({len(flags) - len(todo)} already decided).")
    print("Keys: 1 = Gemini's guess, 2 = the audio's guess, 3 = type a name, r = replay, s = skip, q = save and quit\n")
    player = Player(not args.no_play)
    ov_p = cdir / "overrides.json"

    for n, d in enumerate(todo, 1):
        ln = by_id[d["line"]]
        gem, aud = d["character"], d.get("sounds_like")
        a = min(ln["start"], ln.get("place", ln["start"])) - 0.2
        b = max(ln["end"], ln.get("place_end", ln["end"])) + 0.2

        def show_and_play() -> None:
            print(f"[{n}/{len(todo)}] #{ln['id']}  {mmss(t0 + ln['start'])}  \"{ln['sub_text']}\"")
            if ln.get("dub_text") and ln["dub_text"] != ln["sub_text"]:
                print(f"        dub: \"{ln['dub_text']}\"")
            print(f"   [1] Gemini's guess:  {gem:<18} (voice similarity {d.get('similarity', 0):.2f})")
            print(f"   [2] audio's guess:   {aud or '-':<18} (voice similarity {d.get('sounds_like_similarity', 0):.2f})")
            if (x := auto.get(str(ln["id"]))) and x["sub_text"] == ln["sub_text"]:
                print(f"   automatic decision:  {x['final']:<18} (rule: {x['rule']}"
                      + (f"; {x['clue']}" if x.get("clue") else "") + ")")
            player.play(audio, a, b - a, "original Japanese line")
            for k, who in (("1", gem), ("2", aud)):
                if who and who in banks:
                    player.play(banks[who], 0.0, SAMPLE_S, f"[{k}] {who}'s voice ({SAMPLE_S:.0f} s)")

        show_and_play()
        while True:
            try:
                c = input("   choice [1/2/3/r/s/q]: ").strip().lower()
            except EOFError:
                c = "q"
            if c == "r":
                show_and_play()
                continue
            if c == "q":
                break
            if c == "s":
                print("   skipped\n")
                break
            if c in ("1", "2", "3"):
                if c == "3":
                    print("   known characters: " + ", ".join(cast))
                    name = input("   name: ").strip()
                    if not name:
                        continue
                    match = next((x for x in cast if x.lower() == name.lower()), None)
                    if not match and input(f"   '{name}' speaks no other line (it keeps its own clip as voice). Use it? [y/N] ").strip().lower() != "y":
                        continue
                    name = match or name
                else:
                    name = gem if c == "1" else aud
                    if not name:
                        print("   no audio guess for this line")
                        continue
                if name != ln.get("character"):
                    save_override(ov_p, lines, ln, name)
                review[str(ln["id"])] = {"sub_text": ln["sub_text"], "was": ln.get("character"), "chosen": name}
                review_p.write_text(json.dumps(review, ensure_ascii=False, indent=2) + "\n")
                print(f"   -> {name}" + ("  (changed: this line gets the new voice)" if name != ln.get("character") else "  (unchanged)") + "\n")
                break
            print("   1, 2, 3, r, s or q")
        if c == "q":
            break

    changed = [(int(i), r) for i, r in review.items() if r["chosen"] != r["was"]]
    print(f"\nDecided {len(review)} of {len(flags)} flagged line(s). Lines that will get a new voice ({len(changed)}):")
    for i, r in sorted(changed):
        print(f"  #{i:>3} {r['was']} -> {r['chosen']}: \"{r['sub_text']}\"")
    if changed:
        print(f"Saved in {ov_p.relative_to(WORK.parent)}. Next: uv run prepare --full   (only these lines are regenerated)")


if __name__ == "__main__":
    main()
