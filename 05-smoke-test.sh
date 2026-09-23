#!/usr/bin/env bash
# Run on KALI once the head node is serving, to confirm the cluster works
# end to end and to get a rough tokens/sec number.
#
#   bash 05-smoke-test.sh 192.168.50.1        # <- Windows laptop IP

set -uo pipefail
HEAD="${1:-192.168.50.1}"
PORT="${2:-8080}"
BASE="http://${HEAD}:${PORT}"

command -v curl >/dev/null || { echo "install curl"; exit 1; }
command -v jq   >/dev/null || { echo "install jq: sudo apt install -y jq"; exit 1; }

echo "== 1. health"
curl -fsS --max-time 10 "$BASE/health" && echo || {
    echo "FAIL: head node not answering at $BASE"
    echo "Check Windows Defender Firewall allows inbound TCP/$PORT on the Private profile."
    exit 1
}

echo
echo "== 2. loaded model"
curl -fsS "$BASE/v1/models" | jq -r '.data[].id'

echo
echo "== 3. generation + throughput"
start=$(date +%s.%N)
resp=$(curl -fsS "$BASE/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d '{
          "messages":[{"role":"user","content":"In exactly three sentences, explain what a race condition is."}],
          "max_tokens":160,
          "temperature":0.4,
          "stream":false
        }')
end=$(date +%s.%N)

echo "$resp" | jq -r '.choices[0].message.content'
echo
echo "--- stats ---"
echo "$resp" | jq -r '.usage | "prompt: \(.prompt_tokens) tok, completion: \(.completion_tokens) tok"'
ctok=$(echo "$resp" | jq -r '.usage.completion_tokens // 0')
awk -v s="$start" -v e="$end" -v c="$ctok" 'BEGIN {
    d = e - s;
    printf "wall clock: %.2fs\n", d;
    if (d > 0) printf "throughput: %.2f tok/s (includes network round trip)\n", c / d;
}'

echo
echo "== 4. streaming check"
curl -fsS -N "$BASE/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"Count from 1 to 10."}],"max_tokens":60,"stream":true}' \
    | head -5
echo
echo "OK -- cluster is live. Web UI: $BASE"
