#!/bin/bash
# usage: ci_wait.sh RUN_ID  -> waits for the GitHub Actions run, prints result + failed-step log tail
T=$(cat ~/.config/sakuvision/github-token); R=$1; API=https://api.github.com/repos/kxsaku/sakuvision
while :; do
  s=$(curl -s -H "Authorization: Bearer $T" $API/actions/runs/$R | python3 -c "import json,sys;d=json.load(sys.stdin);print(d['status'],d['conclusion'])")
  case "$s" in completed*) break;; esac; sleep 30
done
echo "RUN $R: $s"
curl -s -H "Authorization: Bearer $T" "$API/actions/runs/$R/jobs" | python3 -c "
import json,sys
for j in json.load(sys.stdin)['jobs']:
  print('JOB',j['id'],j['conclusion'])
  for st in j['steps']: print('  ',st['conclusion'],st['name'])" | tee /tmp/claude-1000/s/815366921457/scratchpad/ci_jobs.txt
J=$(grep '^JOB' /tmp/claude-1000/s/815366921457/scratchpad/ci_jobs.txt | head -1 | awk '{print $2}')
curl -sL -H "Authorization: Bearer $T" $API/actions/jobs/$J/logs > /tmp/claude-1000/s/815366921457/scratchpad/ci_log_$R.txt
echo "log saved: /tmp/claude-1000/s/815366921457/scratchpad/ci_log_$R.txt ($(wc -l < /tmp/claude-1000/s/815366921457/scratchpad/ci_log_$R.txt) lines)"
grep -E "error:|\*\* BUILD|xcodebuild: error" /tmp/claude-1000/s/815366921457/scratchpad/ci_log_$R.txt | sort -u | head -60
