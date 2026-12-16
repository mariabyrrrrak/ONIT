#!/usr/bin/env bash
# bash tools/lr3/check.sh preflight|baseline|protected|waf|final
source "$(dirname "$0")/common.sh"
MODE=${1:-preflight}
need_lab
http() { curl --noproxy '*' -sS --max-time 10 -o /dev/null -w '%{http_code}\n' "$1"; }
snapshot() {
    run compose_valid '^\$|^20' "${DC[@]}" config --quiet
    run nginx_syntax 'syntax is ok|test is successful' "${DC[@]}" exec -T nginx nginx -t
    run containers 'nginx|app|db' "${DC[@]}" ps
    run health '^200$' http http://127.0.0.1/health
    run version 'version' curl --noproxy '*' -sS --max-time 10 http://127.0.0.1/version
    run database 'accepting connections' "${DC[@]}" exec -T db pg_isready -U app -d guestbook
    run infra 'gitea|runner' "${INF[@]}" ps
}
load() {
    local name=$1 n=$2 c=$3
    # Bounded load, always internal nginx URL, never accepts external targets.
    local cname="lr3-ab-$$-$name" monitor
    cleanup_load() {
        docker rm -f "$cname" >/dev/null 2>&1 || true
    }
    trap cleanup_load EXIT
    (
        for i in $(seq 1 30); do
            date -u +%FT%TZ
            docker stats --no-stream $(docker compose ps -q app db) || true
            docker compose exec -T db psql -U app -d guestbook -Atc \
              'SELECT count(*) FROM pg_stat_activity;' || true
            sleep 1
        done
    ) > "$OUT/${name}_resources.txt" 2>&1 &
    monitor=$!
    (
        sleep 1
        docker run --rm --network guestbook_frontend curlimages/curl -sS --max-time 10 \
          -o /dev/null -w '%{http_code}\n' http://nginx/
    ) > "$OUT/${name}_during_other_client.txt" 2>&1 &
    local observer=$!
    run "$name" 'Requests per second:' timeout 60 docker run --rm --name "$cname" \
      --network guestbook_frontend httpd:2.4 ab -s 10 -n "$n" -c "$c" http://nginx/ || true
    # Record another client's actual availability without assuming HTTP 200.
    run "${name}_other_client" '^200$' docker run --rm --network guestbook_frontend \
      curlimages/curl -sS --max-time 10 -o /dev/null -w '%{http_code}\n' http://nginx/ || true
    kill "$monitor" 2>/dev/null || true
    wait "$monitor" 2>/dev/null || true
    wait "$observer" 2>/dev/null || true
    cleanup_load
    trap - EXIT
    # Failed requests and Non-2xx are distinct; retain the complete ab output.
}
case "$MODE" in
preflight)
    run git_branch '^lab3-work$' git branch --show-current
    run git_version '[0-9a-f]{7}' git log -1 --format=%h
    run docker_version 'Version:' docker version
    run compose_version 'Docker Compose version' docker compose version
    run networks 'guestbook_frontend' docker network ls
    run volumes 'VOLUME NAME' docker volume ls
    snapshot
    run runner_sweep 'sweep: false' grep -F 'sweep: false' infra/runner-config.yaml
    run firewall_preflight 'DOCKER-USER' sudo -n iptables -S DOCKER-USER || true
    event port_privacy 'Codespaces Ports UI' '80/3000/8080 private' 'Not inferable from local bindings; verify UI' MANUAL
    ;;
baseline)
    snapshot
    "${DC[@]}" exec -T nginx nginx -T > "$OUT/live_nginx_before.txt" 2>&1
    if grep -Eq '^\s*limit_req\s|^\s*limit_conn\s' "$OUT/live_nginx_before.txt"; then
        event baseline_guard 'nginx -T' 'no enabled limits' 'limits already enabled; do not call this baseline' BLOCKED
        exit 2
    fi
    load baseline_500_50 500 50
    load before_2000_200 2000 200
    ;;
protected)
    snapshot
    load after_2000_200 2000 200
    run rate_429 '^429$' docker run --rm --network guestbook_frontend --entrypoint sh curlimages/curl -c \
      'i=0; while [ "$i" -lt 40 ]; do curl -sS -m 5 -o /dev/null -w "%{http_code}\n" http://nginx/; i=$((i+1)); done'
    run slow_headers 'closed=True.*within_timeout=True' python3 tools/lr3/slow_headers.py
    run limits 'LIMITS_PASS' python3 tools/lr3/resource_limits.py
    # Rewriting the same bind-mounted file (not renaming) avoids stale bind inodes.
    cp nginx/default.conf "$OUT/nginx_final.conf"
    restore_nginx() {
        cat "$OUT/nginx_final.conf" > nginx/default.conf
        "${DC[@]}" exec -T nginx nginx -t && "${DC[@]}" exec -T nginx nginx -s reload
    }
    trap restore_nginx EXIT
    python3 - <<'PY'
from pathlib import Path
p=Path('nginx/default.conf'); s=p.read_text()
assert 'rate=5r/s' in s and 'burst=10' in s
p.write_text(s.replace('rate=5r/s','rate=2r/s').replace('burst=10','burst=5'))
PY
    run tighter_syntax 'test is successful' "${DC[@]}" exec -T nginx nginx -t
    run tighter_reload 'signal process started' "${DC[@]}" exec -T nginx nginx -s reload
    sleep 3
    load tighter_50_1 50 1
    load tighter_500_50 500 50
    restore_nginx
    trap - EXIT
    run final_rate 'rate=5r/s' grep 'rate=5r/s' nginx/default.conf
    ;;
waf)
    restore_waf() { WAF_MODE=On "${DC[@]}" up -d --no-deps --force-recreate waf; }
    trap restore_waf EXIT
    waf_wait() {
        for i in $(seq 1 60); do
            [[ $(http http://127.0.0.1:8080/health 2>/dev/null || true) == 200 ]] && return 0
            sleep 2
        done
        return 1
    }
    waf_requests() {
        local label=$1 attackcode=$2
        run "${label}_normal" '^200$' http http://127.0.0.1:8080/
        run "${label}_sqli" "^${attackcode}$" curl --noproxy '*' -sS --max-time 10 -G \
          --data-urlencode "q=' OR '1'='1" -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/search || true
        run "${label}_xss" "^${attackcode}$" curl --noproxy '*' -sS --max-time 10 -G \
          --data-urlencode 'q=<script>alert(1)</script>' -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/search || true
        "${DC[@]}" logs --no-color --since 3m waf > "$OUT/${label}_waf.log" 2>&1
        run "${label}_rules" 'ModSecurity|anomaly|\[id "[0-9]+' grep -iE \
          'ModSecurity|anomaly|\[id "[0-9]+' "$OUT/${label}_waf.log" || true
        event "${label}_score" 'inspect correlated ModSecurity transaction in log' \
          'rule ID and actual total anomaly score' "${label}_waf.log; requires transaction correlation" REVIEW
    }
    restore_waf
    run waf_ready '^$|.' waf_wait
    waf_requests on 403
    sleep 3
    run direct_sqli '^200$' curl --noproxy '*' -sS --max-time 10 -G \
      --data-urlencode "q=' OR '1'='1" -o /dev/null -w '%{http_code}\n' http://127.0.0.1/search
    run direct_xss '^200$' curl --noproxy '*' -sS --max-time 10 -G \
      --data-urlencode 'q=<script>alert(1)</script>' -o /dev/null -w '%{http_code}\n' http://127.0.0.1/search
    WAF_MODE=DetectionOnly "${DC[@]}" up -d --no-deps --force-recreate waf
    waf_wait
    waf_requests detection 200
    restore_waf
    waf_wait
    waf_requests final_on 403
    trap - EXIT
    ;;
final)
    snapshot
    run root_http '^200$' http http://127.0.0.1/
    run headers_csp "Content-Security-Policy: default-src 'self'" curl --noproxy '*' -sS -D - -o /dev/null http://127.0.0.1/
    run headers_frame 'X-Frame-Options: SAMEORIGIN' curl --noproxy '*' -sS -D - -o /dev/null http://127.0.0.1/
    run headers_nosniff 'X-Content-Type-Options: nosniff' curl --noproxy '*' -sS -D - -o /dev/null http://127.0.0.1/
    run three_healthy '^3 healthy$' bash -c \
      'ids=$(docker compose ps -q app); n=$(echo "$ids" | wc -w); [ "$n" = 3 ]; for id in $ids; do [ "$(docker inspect -f "{{.State.Health.Status}}" "$id")" = healthy ] || exit 1; done; echo "3 healthy"'
    run docker_pytest 'passed' docker build --progress plain --target test -t guestbook:lr3-test ./app
    run search_postgres 'REAL_POSTGRES_PASS' "${DC[@]}" exec -T app python /dev/stdin < tools/lr3/search_postgres.py
    run gitea_http '^200$' http http://127.0.0.1:3000/
    event browser_regression 'open site; submit test-only message; restart app; reopen' \
      'message persists; style renders; all 3 replicas healthy' 'requires recorded browser observation and controlled app restart' MANUAL
    ;;
*) echo 'Unknown phase' >&2; exit 2;;
esac
finish
