#!/usr/bin/env bash
# Make one snip by hand and wait for the result. Proves the server, STT worker and library mounts
# work before any app is involved.
#
#   DIPLE_URL=http://localhost:8787 DIPLE_TOKEN=... scripts/smoke.sh "Author/Title/book.m4b" 600
#
# First argument: audio file, relative to a library root. Second: position in seconds.
set -euo pipefail
: "${DIPLE_URL:?set DIPLE_URL}" "${DIPLE_TOKEN:?set DIPLE_TOKEN}"
path=${1:?audio path relative to a library root}
pos=${2:?position in seconds}
auth=(-H "Authorization: Bearer $DIPLE_TOKEN")

body=$(python3 -c 'import json,sys; print(json.dumps({"source":{"path":sys.argv[1]},"position_s":float(sys.argv[2])}))' "$path" "$pos")
id=$(curl -fsS "${auth[@]}" -H 'Content-Type: application/json' -d "$body" "$DIPLE_URL/v1/snips" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
echo "snip $id queued"

for _ in $(seq 1 600); do
  snip=$(curl -fsS "${auth[@]}" "$DIPLE_URL/v1/snips/$id")
  status=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' <<<"$snip")
  case $status in
    ready)
      python3 -c 'import json,sys; s=json.load(sys.stdin); print("ready: %.1fs to %.1fs" % (s["start_s"], s["end_s"])); print(s["text"])' <<<"$snip"
      echo "clip: $DIPLE_URL/v1/snips/$id/clip?token=..."
      exit 0 ;;
    failed)
      python3 -c 'import json,sys; print("failed:", json.load(sys.stdin)["error"])' <<<"$snip"
      exit 1 ;;
  esac
  sleep 1
done
echo "timed out waiting for the snip" >&2
exit 1
