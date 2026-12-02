#!/usr/bin/env bash
set -euo pipefail

base_url=${BASE_URL:-http://localhost:8080}
base_url=${base_url%/}
expected_backends=${EXPECTED_BACKENDS:-3}

pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

http_status() {
    curl -sS --max-time "$1" -o /dev/null -w '%{http_code}' "$base_url$2"
}

post() {
    curl -fsS --max-time 5 -H 'Content-Type: application/json' -d "$2" "$base_url$1"
}

json_field() {
    python3 -c 'import json, sys; value = json.load(sys.stdin)[sys.argv[1]]; assert isinstance(value, str) and value; print(value)' "$1" 2>/dev/null
}

command -v python3 >/dev/null || fail 'python3 é necessário'
[[ $expected_backends =~ ^[1-9][0-9]*$ ]] || fail 'EXPECTED_BACKENDS deve ser um inteiro positivo'

deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
    remaining=$((deadline - SECONDS))
    if status=$(http_status "$((remaining < 2 ? remaining : 2))" /api/health 2>/dev/null) && [[ $status == 200 ]]; then
        break
    fi
    if (( SECONDS < deadline )); then sleep 1; fi
done
[[ ${status:-} == 200 ]] || fail '/api/health não retornou 200 em 60s'
pass '/api/health retornou 200'

for path in / /breaker; do
    status=$(http_status 5 "$path") && [[ $status == 200 ]] || fail "GET $path (HTTP ${status:-desconhecido})"
    pass "GET $path retornou 200"
done

game_id=$(post /api/create '{"password":"teste"}' | json_field game_id) || fail 'criação da partida'
[[ $game_id =~ ^[[:alnum:]]{8}$ ]] || fail "game_id inválido: $game_id"
pass "partida criada ($game_id)"

result=$(post "/api/guess/$game_id" '{"guess":"outro"}' | json_field result) || fail 'requisição do palpite errado'
[[ $result != Correct ]] || fail 'palpite errado foi aceito'
pass 'palpite errado rejeitado'
result=$(post "/api/guess/$game_id" '{"guess":"teste"}' | json_field result) || fail 'requisição do palpite certo'
[[ $result == Correct ]] || fail "palpite certo retornou: $result"
pass 'palpite certo retornou Correct'

upstreams=()
for ((i = 0; i < 9; i++)); do
    headers=$(curl -fsS --max-time 5 -D - -o /dev/null "$base_url/api/health") || fail "requisição de balanceamento $((i + 1))"
    # Em caso de retry, o último endereço é o backend que respondeu.
    upstream=$(awk '{ sub(/\r$/, "") } tolower($1) == "x-upstream:" && NF > 1 { print $NF }' <<< "$headers")
    [[ -n $upstream ]] || fail 'cabeçalho X-Upstream ausente ou vazio'
    upstreams+=("$upstream")
done
count=$(printf '%s\n' "${upstreams[@]}" | sort -u | awk 'END {print NR}')
[[ $count == "$expected_backends" ]] || fail "balanceamento: $count backends distintos, esperados $expected_backends"
pass "balanceamento: $count backends distintos em 9 requisições"
