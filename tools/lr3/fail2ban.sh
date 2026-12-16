#!/usr/bin/env bash
# Privileged test: separate, never started implicitly by check.sh.
source "$(dirname "$0")/common.sh"
need_lab
[[ ${LR3_FIREWALL_TEST:-} == own-isolated-host ]] || {
    echo 'Read README.md, verify own isolated Docker host; set LR3_FIREWALL_TEST=own-isolated-host'; exit 2;
}
docker network inspect infra_default >/dev/null
[[ $(docker network inspect -f '{{index .Labels "com.docker.compose.project"}}' infra_default) == infra ]]
run firewall_host 'DOCKER-USER' sudo -n iptables -S DOCKER-USER
run firewall_namespace 'DOCKER-USER' "${INF[@]}" run --rm --no-deps \
  --entrypoint iptables fail2ban -S DOCKER-USER
attacker="lr3-auth-$$"
ip=''
cleanup() {
    local cleanup_rc=0
    if [[ -n $ip ]]; then
        "${INF[@]}" exec -T fail2ban fail2ban-client set gitea unbanip "$ip" || cleanup_rc=1
    fi
    docker rm -f "$attacker" >/dev/null 2>&1 || true
    if (( cleanup_rc != 0 )); then
        event cleanup 'unbanip; remove own attacker' 'test IP unbanned' 'UNBAN FAILED: inspect jail immediately' FAIL
    fi
}
trap cleanup EXIT
docker run -d --name "$attacker" --network infra_default --entrypoint sleep \
  python:3.12-alpine 600 > "$OUT/attacker_container.txt"
ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$attacker")
printf '%s\n' "$ip" > "$OUT/attacker_ip.txt"
docker cp tools/lr3/gitea_login.py "$attacker:/probe.py"
# Initial attempt creates an authentic line, including CSRF/session handling.
run one_bad_login 'login_form_response=' docker exec -e "LR3_TEST_USER=${LR3_TEST_USER:-lr3-security-test}" "$attacker" python /probe.py
"${INF[@]}" exec -T gitea sh -c 'grep "Failed authentication attempt" /data/gitea/log/gitea.log | tail -n 20' > "$OUT/gitea_auth_private.log"
run real_source_in_log "$ip" grep -F "from $ip" "$OUT/gitea_auth_private.log"
run filter_real 'Failregex: [1-9][0-9]* total' "${INF[@]}" run --rm --no-deps \
  --entrypoint fail2ban-regex fail2ban /remotelogs/gitea/log/gitea.log /data/filter.d/gitea.conf
"${INF[@]}" --profile sec up -d --no-deps fail2ban
sleep 3
run jail_before 'Currently banned:' "${INF[@]}" exec -T fail2ban fail2ban-client status gitea
for i in $(seq 1 10); do
    # A ban may cause subsequent probes to time out: retain it, not fake success.
    run "bad_login_$i" 'login_form_response=' docker exec -e "LR3_TEST_USER=${LR3_TEST_USER:-lr3-security-test}" \
      "$attacker" python /probe.py || true
done
sleep 3
run jail_ban "$ip" "${INF[@]}" exec -T fail2ban fail2ban-client status gitea
run ban_log 'Found|Ban' "${INF[@]}" logs --no-color --since 5m fail2ban
run docker_user_jump 'f2b-gitea' sudo -n iptables -S DOCKER-USER
run actual_rule "$ip" sudo -n iptables -S f2b-gitea
# Require forbidden source to fail and host to succeed; no claim based on status alone.
if docker exec "$attacker" python -c \
  "import urllib.request; print(urllib.request.urlopen('http://gitea:3000/',timeout=5).status)" \
  > "$OUT/blocked_source.txt" 2>&1; then
    event packet_block 'same attacker GET http://gitea:3000/' 'connection rejected or times out' 'HTTP response received' FAIL
    FAILURES=$((FAILURES+1))
else
    event packet_block 'same attacker GET http://gitea:3000/' 'connection rejected or times out' \
      'request failed; correlate blocked_source.txt with rule counters' REVIEW
fi
run host_access '^200$' curl --noproxy '*' -sS --max-time 5 -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3000/
cleanup
trap - EXIT
run jail_after 'Currently banned:' "${INF[@]}" exec -T fail2ban fail2ban-client status gitea
sudo -n iptables -S f2b-gitea > "$OUT/rules_after.txt"
if grep -Fq "$ip" "$OUT/rules_after.txt"; then
    event rule_cleanup 'iptables -S f2b-gitea' 'no test IP' 'test IP remains' FAIL
    FAILURES=$((FAILURES+1))
else
    event rule_cleanup 'iptables -S f2b-gitea' 'no test IP' 'no test IP' PASS
fi
finish
