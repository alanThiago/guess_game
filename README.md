# Guess Game com Docker Compose

**Acesse [http://localhost:8080](http://localhost:8080).** Para usar outra porta, altere `HTTP_PORT` no [.env](.env) e aplique com `docker compose up -d nginx`.

Jogo de adivinhação com frontend React, API Flask replicada e PostgreSQL. Um único container NGINX serve a interface e distribui as chamadas da API.

```text
Navegador
    |
    v
host:8080 --> nginx:80
                |
                +-- /      --> React (arquivos estaticos)
                |
                +-- /api/  --> upstream (round-robin)
                                     |
                                     v
                      backend1:5000 / backend2:5000 / backend3:5000
                                     |
                                     v
                              db:5432 (PostgreSQL)
                                     |
                                     v
                                volume pgdata
```

## Pré-requisitos

Docker Engine e Docker Compose v2 (2.17 ou superior) ou v5, pelo comando `docker compose`. A subida com volume vazio e o smoke test passaram com v5.5.1 e v2.29.7. A aplicação roda com Python e Node dentro das imagens. Para executar o smoke test no host, use Bash, curl e Python 3.

## Instalação e uso

O repositório já inclui um `.env` de demonstração. Se precisar recriá-lo, use `cp .env.example .env`.

```bash
git clone https://github.com/alanThiago/guess_game.git
cd guess_game
docker compose up -d --build
docker compose ps
./scripts/smoke-test.sh
```

**Maker** cria a partida a partir da palavra secreta e mostra o `game_id`. Em **Breaker**, informe esse ID e tente adivinhar a palavra. O smoke test verifica a interface, os palpites e a distribuição de tráfego. Se mudar a porta para 8081, execute `BASE_URL=http://localhost:8081 ./scripts/smoke-test.sh`.

```bash
docker compose logs -f nginx backend1
docker compose down
```

Use Ctrl+C para sair dos logs. `docker compose down` preserva o volume do banco. **Para apagar todas as partidas**, execute `docker compose down -v`. Esse comando remove o volume `pgdata` do projeto.

## Decisões de design

- **Mesma origem.** O NGINX serve o React e recebe as chamadas da API na mesma origem, dispensando CORS no navegador. O Create React App embute `REACT_APP_BACKEND_URL=/api` no bundle. A barra final em `proxy_pass http://backend/` remove o prefixo, então `/api/health` chega ao Flask como `/health`. O fallback para `index.html` permite acesso direto às rotas da SPA.
- **Balanceamento.** Três serviços explícitos compartilham a configuração por âncora YAML. O upstream estático usa round-robin entre `10.250.10.11–13:5000`, com `max_fails=3`, `fail_timeout=10s` e estado de falhas compartilhado entre workers. Os IPs fixos são preservados quando os containers são recriados. Isso evita a corrida do `resolve`, em que uma atualização do DNS durante uma tentativa de conexão podia resultar em `no live upstreams`. O proxy tem até três tentativas e timeout de conexão de 1 segundo. Pode repetir um POST quando a conexão falha antes do envio. `X-Upstream` mostra os endereços tentados.
- **Sub-rede do proxy.** A rede `web` usa `10.250.10.0/24`, fora dos pools automáticos usuais do Docker. Se houver sobreposição com a rede local, altere a sub-rede e os três `ipv4_address` em `docker-compose.yml`, e ajuste os três endereços em `nginx/default.conf`. Execute `docker compose down` e `docker compose up -d --build` para aplicar a nova rede e o novo upstream.
- **Isolamento e dados.** A rede `web` conecta o NGINX aos backends. A rede interna `data` conecta os backends ao PostgreSQL. Só o NGINX publica porta no host. O volume nomeado `pgdata` preserva os dados após a remoção dos containers.
- **Inicialização e recuperação.** Os serviços usam `restart: unless-stopped` e healthchecks. `depends_on` com `service_healthy` aguarda o banco porque o backend abre a conexão durante a inicialização. As demais réplicas aguardam o `backend1` criar a tabela e responder ao healthcheck na primeira subida. Um container apenas `unhealthy` continua rodando. A dependência com `restart: true` propaga `docker compose restart db` aos backends.
- **Imagens.** O backend usa `python:3.12-slim` e roda como usuário não-root. A imagem do frontend compila o React em `node:18.17.0-alpine` e copia o build para `nginx:1.28-alpine`. As labels OCI de versão recebem a tag pelo argumento `VERSION`.
- **Servidor Flask.** O projeto mantém `flask run`, um servidor de desenvolvimento, para preservar as dependências fornecidas. Adotar Gunicorn exigiria alterar `requirements.txt`, arquivo protegido pelo enunciado. `STOPSIGNAL SIGINT` permite que o Python encerre rapidamente ao receber o sinal do Docker.

## Atualização de componentes

| Variável | Padrão | Finalidade |
|---|---|---|
| `COMPOSE_PROJECT_NAME` | `guessgame` | Prefixo dos recursos do projeto |
| `HTTP_PORT` | `8080` | Porta publicada pelo NGINX |
| `POSTGRES_VERSION` | `16-alpine` | Tag da imagem do PostgreSQL |
| `BACKEND_IMAGE` / `BACKEND_TAG` | `guess-backend` / `1.0.0` | Imagem e tag do Flask |
| `FRONTEND_IMAGE` / `FRONTEND_TAG` | `guess-frontend` / `1.0.0` | Imagem e tag do React com NGINX |
| `SOURCE_URL` | `https://github.com/alanThiago/guess_game` | Fonte nas labels OCI |
| `DB_NAME` / `DB_USER` / `DB_PASSWORD` | `guessgame` / `guess` / `guess_secret` | Credenciais de demonstração |

### Backend e frontend

Altere `BACKEND_TAG` no `.env`, por exemplo para `1.0.1`, e execute:

```bash
docker compose build backend1
docker compose up -d backend1 backend2 backend3
./scripts/smoke-test.sh
```

Para uma atualização gradual, execute `docker compose up -d --no-deps --wait backend1`, depois repita para `backend2` e `backend3`, aguardando cada réplica voltar ao balanceamento. As outras réplicas continuam servindo durante a troca. Use versões compatíveis entre si e com o mesmo esquema do banco.

Para atualizar o frontend, altere `FRONTEND_TAG` e execute `docker compose up -d --build nginx`. O NGINX é único, portanto sua recriação pode causar uma breve interrupção.

### PostgreSQL

Para uma atualização **minor** da mesma série, faça backup, altere `POSTGRES_VERSION` e execute `docker compose up -d db`. A série pode reutilizar o volume. Em seguida, use `docker compose restart db` para reabrir as conexões dos backends. No teste com Compose v5.5.1, a recriação direcionada apenas ao banco deixou os backends com as conexões antigas. Veja [os resultados](docs/TESTES.md#recriação-do-banco).

Uma atualização **major**, como 16 → 17, exige migração. O exemplo usa dump/restore para um volume novo e preserva o volume antigo. Os comandos usam as credenciais de demonstração. Escolha um nome de projeto ainda sem volume, pare as escritas antes do dump e ajuste os nomes se personalizou o `.env`. [Guia de atualização do PostgreSQL](https://www.postgresql.org/docs/17/upgrading.html).

```bash
docker compose stop nginx backend1 backend2 backend3
(umask 077; docker compose exec -T db pg_dumpall -U guess > guessgame-pg16.sql)

# Inicializa um volume novo com um usuário temporário diferente dos usuários do dump.
DB_NAME=postgres DB_USER=migration_admin POSTGRES_VERSION=17-alpine \
  docker compose -p guessgame17 up -d --wait db
DB_NAME=postgres DB_USER=migration_admin POSTGRES_VERSION=17-alpine \
  docker compose -p guessgame17 exec -T db \
  psql -X -v ON_ERROR_STOP=1 -U migration_admin -d postgres < guessgame-pg16.sql

# Libera a sub-rede web do projeto antigo e preserva o volume de origem.
docker compose down

# Usa novamente as credenciais habituais, restauradas pelo dump.
POSTGRES_VERSION=17-alpine docker compose -p guessgame17 up -d --wait
./scripts/smoke-test.sh
```

Depois de validar, defina `COMPOSE_PROJECT_NAME=guessgame17` e `POSTGRES_VERSION=17-alpine` no `.env` para usar o novo projeto nos próximos comandos. O dump contém credenciais e dados. Se a restauração falhar, mantenha o projeto original como fonte de recuperação.

### Registry e rollback

Para usar imagens já publicadas, ajuste `BACKEND_IMAGE` e `FRONTEND_IMAGE` para nomes como `ghcr.io/usuario/guess-backend` e `ghcr.io/usuario/guess-frontend`, e escolha tags existentes. As imagens devem corresponder à configuração deste projeto, incluindo o prefixo `/api` no frontend. Autentique no registry se as imagens forem privadas.

```bash
docker compose pull
docker compose up -d
./scripts/smoke-test.sh
```

Para reverter backend ou frontend, restaure a tag anterior no `.env` e execute `docker compose up -d`. Mantenha a imagem anterior disponível localmente ou no registry. Para voltar de uma versão major do PostgreSQL, use o volume original com sua imagem compatível ou restaure um backup. Trocar apenas a tag do banco após uma migração major não reverte o formato dos dados.

## Resiliência e limitações

Os testes cobrem crash de uma réplica, failover com dois backends, persistência após `down` e `up`, recriação com IP fixo sem reiniciar o NGINX e recuperação após reinício do banco. Consulte [comandos e saídas em docs/TESTES.md](docs/TESTES.md).

- Um `game_id` inexistente pode retornar HTTP 500 pela maneira como a aplicação trata o resultado vazio da consulta.
- Cada backend abre uma única conexão na inicialização. Após um crash do PostgreSQL fora do Compose, `/api/health` pode continuar em HTTP 200 enquanto as operações com dados falham. Quando o banco voltar a `healthy`, execute `docker compose restart backend1 backend2 backend3`.

## Estrutura do repositório

| Caminho | Descrição |
|---|---|
| `README.md` | Arquitetura e guia de operação |
| `docs/APP.md` | README original da aplicação |
| `docs/TESTES.md` | Evidências dos testes de resiliência |
| `docker-compose.yml` | Serviços, redes, volume e healthchecks |
| `.env` | Versões, porta e credenciais de demonstração |
| `.env.example` | Modelo para recriar o `.env` |
| `.dockerignore` | Exclusões do contexto de build |
| `Dockerfile` | Imagem do backend Flask |
| `frontend/Dockerfile` | Build React e imagem final do NGINX |
| `nginx/default.conf` | Proxy, balanceamento e roteamento da SPA |
| `scripts/smoke-test.sh` | Teste fim a fim e verificação do balanceamento |
| `run.py` | Ponto de entrada do Flask |
| `guess/` | Rotas e regras do jogo |
| `repository/` | Implementações de persistência |
| `requirements*.txt` | Dependências Python da aplicação |
| `frontend/src/` e `frontend/public/` | Fontes e arquivos públicos do React |
| `frontend/package.json` e `frontend/package-lock.json` | Dependências e scripts do frontend |
| `tests/` e `frontend/cypress/` | Testes originais da aplicação |
