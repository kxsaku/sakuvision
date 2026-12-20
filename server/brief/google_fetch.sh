#!/bin/bash
# Reads Gmail + Google Calendar through Claude's claude.ai connectors (read-only tools only)
# and writes ~/.sakuvision/brief-google.json for the morning brief.
set -u
if ! command -v claude >/dev/null; then
  echo "google_fetch: claude not found on PATH ($PATH); nothing fetched" >&2
  exit 2
fi
OUT=~/.sakuvision/brief-google.json; TMP=$OUT.tmp
NOW_PT=$(TZ=America/Los_Angeles date '+%A %Y-%m-%d %H:%M %Z')
SINCE_EPOCH=$(date -d '-18 hours' +%s); SINCE_PT=$(TZ=America/Los_Angeles date -d @$SINCE_EPOCH '+%A %Y-%m-%d %H:%M')
CAL_FROM=$(TZ=America/Los_Angeles date -d '-14 days' +%Y-%m-%dT00:00:00); CAL_TO=$(TZ=America/Los_Angeles date -d '+9 days' +%Y-%m-%dT00:00:00)
PROTON=$(timeout 60 python3 "$(dirname "$0")/proton_headers.py" 18 2>&1 | head -80)
P=$(sed -e "s|{NOW_PT}|$NOW_PT|" -e "s|{SINCE_PT}|$SINCE_PT|" -e "s|{SINCE_EPOCH}|$SINCE_EPOCH|" \
        -e "s|{CAL_FROM}|$CAL_FROM|" -e "s|{CAL_TO}|$CAL_TO|" "$(dirname "$0")/google_prompt.md" | PROTON="$PROTON" python3 -c "
import os,sys,json
a=json.load(open(os.path.expanduser('~/.sakuvision/brief-accounts.json')))
print(sys.stdin.read().replace('{PROTON}',os.environ['PROTON']).replace('{GCAL_ID}',a['gcal_id']).replace('{PROTON_ADDR}',a['proton']))")
RO="mcp__claude_ai_Gmail__search_threads mcp__claude_ai_Gmail__get_thread mcp__claude_ai_Gmail__get_message mcp__claude_ai_Gmail_3d19d0a0__search_threads mcp__claude_ai_Gmail_3d19d0a0__get_thread mcp__claude_ai_Gmail_3d19d0a0__get_message mcp__claude_ai_Google_Calendar__list_calendars mcp__claude_ai_Google_Calendar__list_events mcp__claude_ai_Google_Calendar__search_events mcp__claude_ai_Google_Calendar__get_event ToolSearch"
cd /tmp && timeout 600 claude -p "$P" --model sonnet --tools "ToolSearch" --allowedTools $RO \
  --disallowedTools "mcp__claude_ai_Gmail__send_message mcp__claude_ai_Gmail__reply mcp__claude_ai_Gmail__forward mcp__claude_ai_Gmail__create_draft mcp__claude_ai_Gmail__update_draft mcp__claude_ai_Gmail__trash_message mcp__claude_ai_Gmail__trash_thread mcp__claude_ai_Google_Calendar__create_event mcp__claude_ai_Google_Calendar__update_event mcp__claude_ai_Google_Calendar__delete_event mcp__claude_ai_Google_Calendar__respond_to_event mcp__claude_ai_Google_Drive__share_file mcp__saku-texts" \
  < /dev/null > "$TMP" 2>"$TMP.err"
rc=$?
python3 - "$TMP" "$OUT" "$rc" <<'PY'
import json, sys, time, re
tmp, out, rc = sys.argv[1], sys.argv[2], int(sys.argv[3])
raw = open(tmp).read()
m = re.search(r"\{.*\}", raw, re.S)
try:
    d = json.loads(m.group(0)) if m else None
except Exception:
    d = None
if not isinstance(d, dict):
    err = open(tmp + ".err").read()[-300:] if __import__("os").path.exists(tmp + ".err") else ""
    print(f"google_fetch: no JSON (rc={rc}): {raw[-300:]!r} stderr: {err!r}", file=sys.stderr); sys.exit(1)
d["generated_at"] = time.time()
open(out + ".new", "w").write(json.dumps(d, ensure_ascii=False, indent=1))
import os; os.replace(out + ".new", out); os.chmod(out, 0o600)
print(f"google_fetch: {len(d.get('events', []))} events, {len(d.get('email', []))} emails, errors={d.get('errors')}")
PY
