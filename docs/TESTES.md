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

Na versão anterior, `POST /api/create` retornou HTTP 502 logo após a parada de uma réplica. O NGINX podia manter o IP antigo por até 10 segundos (`resolver valid=10s`). Por padrão, o NGINX não tenta outra réplica para um POST que já foi encaminhado. Como as rotas do jogo usam POST, a configuração passou a incluir `non_idempotent` e `proxy_next_upstream_tries 3`. Se a primeira réplica gravar uma partida e cair antes de responder, o retry pode deixar uma partida órfã.

```bash
post_batch() {
  for i in $(seq 1 30); do
    curl -s -o /dev/null -w '%{http_code}\n' -X POST localhost:8080/api/create \
      -H 'Content-Type: application/json' -d '{"password":"x"}'
  done | sort | uniq -c
}

docker compose up -d --build nginx
docker compose exec -T nginx nginx -t
docker compose stop backend3
post_batch
EXPECTED_BACKENDS=2 ./scripts/smoke-test.sh
docker compose start backend3 && sleep 15 && ./scripts/smoke-test.sh

cid=$(docker compose ps -q backend2)
pid=$(docker inspect -f '{{.State.Pid}}' "$cid")
test "$pid" -gt 1
docker run --rm --network none --pid=host --cap-drop=ALL --cap-add=KILL alpine kill -9 "$pid"
post_batch
docker compose up -d --no-build --wait backend2
docker inspect -f '{{.RestartCount}}' "$cid"
./scripts/smoke-test.sh
```

```text
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
Container guessgame-backend3-1 Stopped
Após stop: 30 200
PASS palpite certo retornou Correct
PASS balanceamento: 2 backends distintos em 9 requisições
Container guessgame-backend3-1 Started
PASS balanceamento: 3 backends distintos em 9 requisições
Após crash: 30 200
RestartCount do backend2: 0 -> 1
PASS balanceamento: 3 backends distintos em 9 requisições
```

Os dois lotes começaram imediatamente após a falha, sem espera pela atualização do DNS. O smoke test saiu com código 0 com duas réplicas após a parada e com três réplicas após cada recuperação.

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

## D. Recriação do backend com IP novo

A primeira recriação reaproveitou o IP `172.19.0.2`. Para testar a resolução dinâmica, parei o backend e deixei um container temporário ocupar o endereço liberado antes de recriá-lo.

```bash
web_ip() { docker inspect -f '{{(index .NetworkSettings.Networks "guessgame_web").IPAddress}}' "$1"; }
nginx_state() { docker inspect -f '{{.Id}} {{.State.StartedAt}}' "$(docker compose ps -q nginx)"; }
web_ip "$(docker compose ps -q backend1)"
nginx_state
docker compose stop backend1
reserve=$(docker run --rm -d --network guessgame_web --entrypoint sleep guess-frontend:1.0.0 120)
web_ip "$reserve"
docker compose up -d --force-recreate --no-deps backend1
web_ip "$(docker compose ps -q backend1)"
nginx_state
sleep 12
./scripts/smoke-test.sh
for i in 1 2 3; do
  curl -fsS -D - -o /dev/null http://localhost:8080/api/health | grep -i '^x-upstream:'
done
docker stop "$reserve"
```

```text
antes: 172.19.0.4
reserva: 172.19.0.4
depois: 172.19.0.6
NGINX antes e depois: 6795c24b990f… 2026-12-01T23:34:40.390557548Z
PASS balanceamento: 3 backends distintos em 9 requisições
X-Upstream: 172.19.0.6:5000
X-Upstream: 172.19.0.3:5000
X-Upstream: 172.19.0.2:5000
```

O ID e o horário de início do NGINX permaneceram iguais.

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
