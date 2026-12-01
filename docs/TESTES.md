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

Neste ambiente, `docker kill --signal=SIGKILL "$(docker compose ps -q backend2)"` deixou o container em `Exited (137)` com `RestartCount=0`. Após religá-lo, enviei `SIGINT` ao Flask de dentro do container e aguardei o healthcheck.

```bash
docker compose start backend2
sleep 12
cid=$(docker compose ps -q backend2)
docker compose exec -T backend2 sh -c 'kill -INT 1'
# Aguarde até o healthcheck voltar a healthy.
docker inspect -f '{{.RestartCount}} {{.State.Health.Status}}' "$cid"
docker compose ps backend2
./scripts/smoke-test.sh
```

```text
1 healthy
guessgame-backend2-1   ...   Up 6 seconds (healthy)
PASS balanceamento: 3 backends distintos em 9 requisições
```

O mesmo container voltou com o contador incrementado e o smoke test saiu com código 0.
A política de reinício reage à saída do processo. Um healthcheck com estado `unhealthy` por si só não reinicia o container.

## B. Failover

```bash
docker compose stop backend3
EXPECTED_BACKENDS=2 ./scripts/smoke-test.sh
docker compose start backend3
```

```text
Container guessgame-backend3-1 Stopped
PASS palpite certo retornou Correct
PASS balanceamento: 2 backends distintos em 9 requisições
Container guessgame-backend3-1 Started
```

O smoke test saiu com código 0 enquanto a terceira réplica estava parada.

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

```bash
docker compose restart db
docker compose up -d --no-build --wait db
curl -sS -w '\nHTTP %{http_code}\n' http://localhost:8080/api/health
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
Container guessgame-db-1 Healthy
{"status":"ok"}
HTTP 200
POST /api/create HTTP 500
POST /api/create HTTP 500
POST /api/create HTTP 500
PASS partida criada (JMqBL1yW)
PASS palpite certo retornou Correct
PASS balanceamento: 3 backends distintos em 9 requisições
```

Cada backend mantém uma conexão com o banco aberta desde a inicialização. O reinício do PostgreSQL invalida essa conexão, e `/api/health` consulta apenas o Flask. A recuperação operacional é executar `docker compose restart backend1 backend2 backend3` depois de o banco voltar a `healthy`. Após o procedimento, os cinco serviços estavam saudáveis e o smoke test saiu com código 0.
