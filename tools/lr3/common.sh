#!/usr/bin/env bash
# Source from a phase script, never enable shell tracing: logs are private.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
OUT=${LR3_EVIDENCE:-"$HOME/lr3_evidence/$(date -u +%Y%m%dT%H%M%SZ)"}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
case "$OUT/" in "$ROOT/"*) echo 'Evidence must be outside Git repository' >&2; exit 2;; esac
export OUT
FAILURES=0
DC=(docker compose)
INF=(docker compose -f infra/docker-compose.yml -f infra/docker-compose.runner.yml)
event() {
    python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import datetime,json,os,sys
name,command,expected,actual,status=sys.argv[1:]
entry=dict(time=datetime.datetime.now(datetime.timezone.utc).isoformat(),experiment=name,
           command=command,expected=expected,actual=actual,status=status)
with open(os.path.join(os.environ['OUT'],'experiments.jsonl'),'a',encoding='utf-8') as f:
    f.write(json.dumps(entry,ensure_ascii=False)+'\n')
print(status+': '+name)
PY
}
run() {
    local name=$1 pattern=$2; shift 2
    local cmd rc=0 status=PASS
    printf -v cmd '%q ' "$@"
    { date -u +%FT%TZ; printf '$ %s\n' "$cmd"; } > "$OUT/$name.txt"
    "$@" >> "$OUT/$name.txt" 2>&1 || rc=$?
    if (( rc != 0 )) || ! grep -Eq -- "$pattern" "$OUT/$name.txt"; then
        status=FAIL; FAILURES=$((FAILURES+1))
    fi
    event "$name" "$cmd" "exit 0; output matches: $pattern" "exit=$rc; $name.txt" "$status"
    [[ $status == PASS ]]
}
need_lab() {
    [[ $(uname -s) == Linux ]] || { echo 'Linux Docker host required'; exit 2; }
    [[ $(git branch --show-current) == lab3-work ]] || { echo 'Use lab3-work, never main'; exit 2; }
    docker info >/dev/null
    docker network inspect guestbook_frontend >/dev/null
    [[ $(docker network inspect -f '{{index .Labels "com.docker.compose.project"}}' guestbook_frontend) == guestbook ]]
    docker compose config --quiet
}
finish() {
    echo "Private evidence: $OUT; failed assertions: $FAILURES"
    (( FAILURES == 0 ))
}
on_error() {
    local code=$?
    trap - ERR
    event phase_abort "$BASH_COMMAND" 'successful command or explicitly handled failure' "exit=$code; phase aborted" FAIL
    exit "$code"
}
trap on_error ERR
