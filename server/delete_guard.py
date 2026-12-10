#!/usr/bin/env python3
"""PreToolUse hook for the SakuVision voice Claude: deletions need Brandon's spoken yes.

Brandon (Dec 10 2026): "add the guard, but make it loose." Anything that deletes, wipes or
destroys is held until the answer before it asked him ("... Shall I?") and his reply was
any kind of yes ("yes", "sure", "yeah", "uh huh", "of course", ...). Everything else runs.
The server decides whether the current question is such a yes (GET /internal/confirm).

Exit 0 = allow; exit 2 = block, and stderr goes back to Claude.
"""
import json
import os
import re
import shlex
import sys
import urllib.request
from pathlib import Path

DESTRUCTIVE_BASH = [
    r"(^|[\s;&|(`$])(sudo\s+)?(rm|rmdir|unlink|shred|wipefs|mkfs(\.\w+)?|lvremove|vgremove|pvremove)\b",
    r"\bdd\s+.*\bof=",
    r"\bfind\b.*\s-delete\b", r"\bfind\b.*-exec\s+rm\b",
    r"\bdocker\s+(rm|rmi)\b", r"\bdocker\s+(volume|network|image|container|system|builder)\s+(rm|prune)\b",
    r"\bdocker\s+compose\b.*\bdown\b.*\s(-v|--volumes|--rmi)\b",
    r"\bgit\s+(clean|rm)\b", r"\bgit\s+reset\s+--hard\b", r"\bgit\s+push\b.*\s(-f|--force)\b",
    r"\bgit\s+branch\s+.*-D\b",
    r"\b(drop\s+(table|database|schema)|delete\s+from|truncate\s+table)\b",
    r"\brsync\b.*--delete", r"(-X|--request)\s*DELETE\b",
    r"\b(Remove-Item|Remove-VM|Remove-VMSnapshot|Format-Volume|Clear-Disk)\b", r"(^|[\s;&|])(del|erase|rd)\s+",
    r"\b(zfs|zpool)\s+destroy\b", r"\bgio\s+trash\b", r"\btrash(-put)?\s",
    r"\bsystemctl\s+.*\b(mask)\b", r">\s*/dev/sd[a-z]",
]
DESTRUCTIVE_TOOL = re.compile(r"(delete|trash|remove|destroy|purge|wipe|erase)", re.I)
SAFE_TMP = ("/tmp/", "/var/tmp/")


def bash_is_destructive(cmd: str) -> bool:
    hits = [p for p in DESTRUCTIVE_BASH if re.search(p, cmd, re.I | re.M)]
    if not hits:
        return False
    # Cleaning up its own scratch files in /tmp is not his data: allow plain rm there.
    if all("rm|rmdir|unlink" in p for p in hits):
        try:
            words = shlex.split(cmd)
        except ValueError:
            return True
        segs, cur = [], []
        for w in words:
            if w in (";", "&&", "||", "|"):
                segs.append(cur)
                cur = []
            else:
                cur.append(w)
        segs.append(cur)
        targets = []
        for seg in segs:
            seg = [w for w in seg if w != "sudo"]
            if seg and seg[0] in ("rm", "rmdir", "unlink"):
                targets += [w for w in seg[1:] if not w.startswith("-")]
        if targets and all(t.startswith(SAFE_TMP) for t in targets):
            return False
    return True


def confirmed() -> bool:
    state = Path(os.environ.get("SAKUVISION_STATE", Path.home() / ".sakuvision"))
    port = os.environ.get("SAKUVISION_PORT", "18790")
    try:
        token = (state / "token").read_text().strip()
        req = urllib.request.Request(f"http://127.0.0.1:{port}/internal/confirm",
                                     headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=3) as r:
            return r.status == 200
    except Exception:
        return False


def main() -> None:
    try:
        ev = json.load(sys.stdin)
    except ValueError:
        sys.exit(0)
    name = ev.get("tool_name") or ""
    inp = ev.get("tool_input") or {}
    if name == "Bash":
        risky = bash_is_destructive(str(inp.get("command") or ""))
    elif name.startswith("mcp__") and not name.startswith("mcp__sakuvision__"):
        risky = bool(DESTRUCTIVE_TOOL.search(name.split("__")[-1]))
    else:
        risky = False
    if not risky or confirmed():
        sys.exit(0)
    sys.stderr.write(
        "SakuVision voice guard: this deletes or destroys something, and Brandon has not said yes "
        "to it yet. Do not run it now and do not try another way around this. First find out "
        "exactly what it would affect (read-only checks are fine), then tell him plainly what "
        "will be deleted (what, where, how many) and ask 'Shall I?' (scale the question to how "
        "big it is). Run it only after his next reply is a yes; any kind of yes counts.")
    sys.exit(2)


if __name__ == "__main__":
    main()
