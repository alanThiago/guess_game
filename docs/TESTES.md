# Testes de resiliência

Executados em 1º de dezembro de 2026 com a aplicação local na porta 8080. As saídas abaixo são trechos das execuções.

```bash
docker compose config -q
docker compose up -d --build --wait
docker compose ps
./scripts/smoke-test.sh
```

`config -q` saiu com código 0, e `ps` mostrou os cinco serviços como `healthy`.
O smoke test usa Bash, curl e Python 3. Por padrão, usa `BASE_URL=http://localhost:8080` e `EXPECTED_BACKENDS=3`.
Cada execução que chega à etapa de criação grava uma partida no banco.

```text
PASS /api/health retornou 200
PASS GET / retornou 200
PASS GET /breaker retornou 200
PASS partida criada (33QR5bmE)
PASS palpite errado rejeitado
PASS palpite certo retornou Correct
PASS balanceamento: 3 backends distintos em 9 requisições
```

## A. Reinício automático

`docker stop` e `docker kill --signal=SIGKILL` são paradas manuais. Nesse caso, o Docker suspende a política de reinício. O teste anterior com `docker kill` deixou o container em `Exited (137)` com `RestartCount=0`, resultado esperado. [Políticas de reinício do Docker](https://docs.docker.com/engine/containers/start-containers-automatically/).

Para simular um crash no Docker Desktop, o teste enviou SIGKILL diretamente ao PID na VM Linux. O container auxiliar compartilhou o namespace de PID do host, sem rede e com apenas a capacidade `KILL`.

```bash
cid=$(docker compose ps -q backend2)
pid=$(docker inspect -f '{{.State.Pid}}' "$cid")
test "$pid" -gt 1
docker inspect -f '{{.RestartCount}}' "$cid"
docker run --rm --network none --pid=host --cap-drop=ALL --cap-add=KILL alpine kill -9 "$pid"
sleep 5
docker inspect -f '{{.RestartCount}} {{.State.ExitCode}} {{.State.Status}}' "$cid"
docker events --since 2m --until 1s --filter event=die --filter container="$cid" --format '{{.Actor.Attributes.exitCode}}' | tail -n 1
docker compose up -d --no-build --wait backend2
docker compose ps backend2
./scripts/smoke-test.sh
```

```text
0
1 0 running
137
guessgame-backend2-1   ...   Up 6 seconds (healthy)
PASS balanceamento: 3 backends distintos em 9 requisições
```

O mesmo container voltou com o contador incrementado, atingiu `healthy` e passou no smoke test. O `inspect` mostrou o estado da execução atual, e o evento `die` registrou o código 137 da execução encerrada.

Como observação, `docker compose exec -T backend2 sh -c 'kill -INT 1'` também acionou o reinício no teste anterior, por saída limpa do Flask (código 0). Um healthcheck com estado `unhealthy` por si só não reinicia o container.

## B. Failover

Na reprodução anterior à correção, após o crash de `backend2` e a parada de `backend3`, 1 de 15 POSTs retornou HTTP 502 com `X-Upstream: 172.19.0.3:5000, backend`. O log fornecido na reprodução registrou:

```text
[error] backend3 could not be resolved (3: Host not found)
[error] *37 upstream timed out (110) while connecting ... 172.19.0.3:5000
[error] *37 no live upstreams while connecting to upstream
```

A re-resolução removeu `backend3` durante o timeout de conexão. A configuração atual mantém os três endereços do upstream fixos, limita a conexão a 1 segundo e permite até três tentativas. Falhas de conexão anteriores ao envio do POST continuam elegíveis para retry.

Execute em ambiente descartável. O `down -v` apaga o volume de partidas.

```bash
post_batch() {
  for i in $(seq 1 30); do
    curl -s -o /dev/null -w '%{http_code}\n' -X POST localhost:8080/api/create \
      -H 'Content-Type: application/json' -d '{"password":"x"}'
  done | sort | uniq -c
}

docker compose down -v
docker compose up -d --build --wait
./scripts/smoke-test.sh

for mode in crash-stop stop; do
  for round in $(seq 1 10); do
    if [ "$mode" = crash-stop ]; then
      cid=$(docker compose ps -q backend2)
      pid=$(docker inspect -f '{{.State.Pid}}' "$cid")
      test "$pid" -gt 1 || exit 1
      docker run --rm --network none --pid=host --cap-drop=ALL --cap-add=KILL alpine kill -9 "$pid"
      sleep 20
    fi
    docker compose stop backend3
    printf '%s %s\n' "$mode" "$round"
    post_batch
    docker compose start backend3
    sleep 15
  done
done
```

```text
crash-stop 01: 30 200
crash-stop 02: 30 200
crash-stop 03: 30 200
crash-stop 04: 30 200
crash-stop 05: 30 200
crash-stop 06: 30 200
crash-stop 07: 30 200
crash-stop 08: 30 200
crash-stop 09: 30 200
crash-stop 10: 30 200
crash-stop total: 300/300 HTTP 200
stop 01: 30 200
stop 02: 30 200
stop 03: 30 200
stop 04: 30 200
stop 05: 30 200
stop 06: 30 200
stop 07: 30 200
stop 08: 30 200
stop 09: 30 200
stop 10: 30 200
stop total: 300/300 HTTP 200
```

Cada lote começou logo após a parada de `backend3`. Nas rodadas com crash, o contador de reinícios de `backend2` aumentou em um e o container voltou a `healthy` antes da parada de `backend3`.

A subida limpa com `up -d --build --wait` também foi repetida com o binário standalone do Compose v2.29.7. Os cinco serviços ficaram `healthy` e o smoke test reportou `PASS balanceamento: 3 backends distintos em 9 requisições`.

## C. Persistência do jogo

```bash
game=$(curl -fsS -H 'Content-Type: application/json' \
  -d '{"password":"teste"}' http://localhost:8080/api/create)
printf '%s\n' "$game"
game_id=$(printf '%s' "$game" | python3 -c 'import json,sys; print(json.load(sys.stdin)["game_id"])')
docker compose down
docker compose up -d
curl -fsS -H 'Content-Type: application/json' \
  -d '{"guess":"teste"}' "http://localhost:8080/api/guess/$game_id"
```

```text
{"game_id":"aM5UxaCE"}
Container guessgame-db-1 Removed
Container guessgame-db-1 Healthy
Container guessgame-nginx-1 Started
{"result":"Correct"}
```

O `down` preservou o volume nomeado e o jogo foi recuperado pelo mesmo ID.

## D. Recriação do backend com IP fixo

```bash
web_ip() { docker inspect -f '{{(index .NetworkSettings.Networks "guessgame_web").IPAddress}}' "$1"; }
nginx_state() { docker inspect -f '{{.Id}} {{.State.StartedAt}}' "$(docker compose ps -q nginx)"; }
web_ip "$(docker compose ps -q backend1)"
nginx_state
docker compose up -d --force-recreate --no-deps backend1
web_ip "$(docker compose ps -q backend1)"
nginx_state
# Aguarde até o healthcheck do backend1 voltar a healthy.
./scripts/smoke-test.sh
```

```text
backend1 IP: 10.250.10.11 -> 10.250.10.11
NGINX antes: 3ee5936148a2… 2026-12-02T00:16:29.874070251Z
NGINX depois: 3ee5936148a2… 2026-12-02T00:16:29.874070251Z
PASS balanceamento: 3 backends distintos em 9 requisições
```

## E. Reinício do PostgreSQL

### Reinício explícito via Compose

Com `depends_on.db.restart: true`, o Compose reiniciou os três backends após o banco no teste com a versão v5.5.1. [Ordem de inicialização e parada no Compose](https://docs.docker.com/compose/how-tos/startup-order/).

```bash
docker compose restart db
docker compose ps
./scripts/smoke-test.sh
```

```text
Container guessgame-db-1 Healthy
Container guessgame-backend3-1 Restarting
Container guessgame-backend2-1 Restarting
Container guessgame-backend1-1 Restarting
backend1/backend2/backend3: Up Less than a second (health: starting)
PASS balanceamento: 3 backends distintos em 9 requisições
```

### Recriação do banco

```bash
docker compose up -d --force-recreate db
docker compose ps
./scripts/smoke-test.sh
```

```text
Container guessgame-db-1 Recreated
Container guessgame-db-1 Started
PASS /api/health retornou 200
curl: (22) The requested URL returned error: 500
FAIL criação da partida
```

No Compose v5.5.1, esse comando selecionou apenas o banco. O `StartedAt` dos três backends permaneceu igual. Para recriar o banco junto com os dependentes em uma única operação, inclua os quatro serviços:

```bash
docker compose up -d --force-recreate db backend1 backend2 backend3
./scripts/smoke-test.sh
```

```text
Container guessgame-db-1 Recreated
Container guessgame-backend1-1 Recreated
Container guessgame-backend3-1 Recreated
Container guessgame-backend2-1 Recreated
PASS partida criada (S0bhcmcr)
PASS palpite certo retornou Correct
PASS balanceamento: 3 backends distintos em 9 requisições
```

### Crash do PostgreSQL fora do Compose

```bash
cid=$(docker compose ps -q db)
pid=$(docker inspect -f '{{.State.Pid}}' "$cid")
test "$pid" -gt 1
docker inspect -f '{{.RestartCount}}' "$cid"
docker run --rm --network none --pid=host --cap-drop=ALL --cap-add=KILL alpine kill -9 "$pid"
sleep 5
docker inspect -f '{{.RestartCount}} {{.State.ExitCode}} {{.State.Status}}' "$cid"
docker compose up -d --no-build --wait db
curl -sS -o /dev/null -w 'GET /api/health HTTP %{http_code}\n' http://localhost:8080/api/health
for i in 1 2 3; do
  curl -sS -o /dev/null -w 'POST /api/create HTTP %{http_code}\n' \
    -H 'Content-Type: application/json' -d '{"password":"teste"}' http://localhost:8080/api/create
done
docker compose restart backend1 backend2 backend3
docker compose up -d --no-build --wait
docker compose ps
./scripts/smoke-test.sh
```

```text
0
1 0 running
Container guessgame-db-1 Healthy
GET /api/health HTTP 200
POST /api/create HTTP 500
POST /api/create HTTP 500
POST /api/create HTTP 500
PASS partida criada (Y0tVdm5I)
PASS palpite certo retornou Correct
PASS balanceamento: 3 backends distintos em 9 requisições
```

Cada backend mantém uma conexão com o banco aberta desde a inicialização. O reinício do PostgreSQL invalida essa conexão, e `/api/health` consulta apenas o Flask. A recuperação operacional é executar `docker compose restart backend1 backend2 backend3` depois de o banco voltar a `healthy`. Após o procedimento, os cinco serviços estavam saudáveis e o smoke test saiu com código 0.

## F. Reinício do NGINX com uma réplica parada

```bash
docker compose stop backend3
docker compose restart nginx
# Aguarde o healthcheck do NGINX.
docker compose ps nginx backend3
EXPECTED_BACKENDS=2 ./scripts/smoke-test.sh
docker compose start backend3
# Aguarde o healthcheck e a janela de fail_timeout de 10s.
./scripts/smoke-test.sh
```

```text
Container guessgame-backend3-1 Stopped
Container guessgame-nginx-1 Started
guessgame-nginx-1   ...   Up 10 seconds (healthy)
PASS balanceamento: 2 backends distintos em 9 requisições
Container guessgame-backend3-1 Started
FAIL balanceamento: 2 backends distintos, esperados 3
PASS balanceamento: 3 backends distintos em 9 requisições
```

O primeiro teste após religar `backend3` foi feito assim que o healthcheck passou e ainda observou duas réplicas. Na repetição, com `backend3` no ar havia 20 segundos, o NGINX já voltara a enviar tráfego às três.
