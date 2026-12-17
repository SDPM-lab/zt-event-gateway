# zt-event-gateway

**English** | [繁體中文](./README_CN.md)

> A zero-trust, event-driven distributed transaction API gateway built on
> **SPIFFE/SPIRE** workload identity, **nested LSVID** identity chains, and a
> **Saga**-orchestrated RabbitMQ pipeline.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
![PHP](https://img.shields.io/badge/PHP-%5E8.3-777bb4)
![SPIRE](https://img.shields.io/badge/SPIRE-1.12-blue)

This repository is the reference implementation accompanying the master's thesis
comparing **SPIFFE + Keycloak + LSVID** against a **HashiCorp Vault PKI** baseline
for service-to-service identity in an event-driven micro-service gateway.

---

## Table of Contents

- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Configuration](#configuration)
- [Security note](#security-note)
- [Testing](#testing)
- [Reproducing the research](#reproducing-the-research)
- [Troubleshooting](#troubleshooting)
- [Key environment variables](#key-environment-variables)
- [License & citation](#license--citation)

---

## Architecture

A single ingress gateway accepts orders over HTTP, wraps them in a canonical
envelope stamped with a SPIFFE identity + freshly minted LSVID, and publishes to
RabbitMQ. A worker consumes the events and drives a distributed Saga across three
downstream services (create order → deduct inventory → charge wallet → confirm),
with compensating transactions on failure.

```
Client ──HTTP──▶ Gateway (OpenSwoole :8080)
                   │  mint LSVID L0, publish canonical envelope
                   ▼
              RabbitMQ (events exchange ─▶ order_queue)
                   │
                   ▼
              php-worker ── RequestConsumer → EventConsumer → OrderSaga
                   │  validate envelope + SPIFFE trust domain + LSVID chain
                   │  extend LSVID L1 → L2, inject mTLS
                   ├──▶ Order-Service      (:8082)
                   ├──▶ Production-Service (:8083)
                   └──▶ User-Service       (:8084)

Identity plane:  SPIRE Server ─▶ SPIRE Agent ─▶ spiffe-watcher ─▶ SHM (seqlock)
                                                                  ▲
                                          Gateway / Worker read SVID + bundle here
```

**LSVID nested chain**

```
Gateway mints L0 (iss=gateway, aud=worker)
  → Worker extends to L1 (nested=L0, iss=worker, aud=worker)
    → SpiffeLsvidFilter extends to L2 (nested=L1, aud=downstream-service)
      → downstream verifies the full chain L0 → L1 → L2
```

For the full component responsibility table and request lifecycle, see
[`CLAUDE.md`](./CLAUDE.md).

---

## Repository layout

```
bin/
  gateway.php            OpenSwoole HTTP server — ingress, L0 LSVID minting
  worker.php             RabbitMQ consumer — LSVID validation, Saga dispatch
  spiffe-watcher.php     SPIFFE SVID rotation daemon + SHM writer
  keycloak-watcher.php   Keycloak service-account token + JWKS warmer (optional)
src/
  EventBus.php  Saga.php  HandlerScanner.php  QueueTopology.php
  MessageQueue/  Worker/  Ingress/  EventStore/
  Spiffe/                SPIFFE/SPIRE integration (SHM, TLS, Source, LSVID)
  Keycloak/              OAuth2 client-credentials layer (optional)
anser-gateway/           HTTP controllers, filters (SpiffeLsvidFilter), routing
Sagas/OrderSaga.php      order Saga (7 event handlers)
Event-Driven/Events/     8 event classes
Services/                Order / Production / User services (in-tree)
  Order_service/         each ships its own docker-compose.yml + SPIRE Agent
  Production_service/
  User_service/
packages/
  php-spiffe/            SPIFFE Workload API client (bundled)
  php-lsvid/             LSVID signer / validator (bundled, Apache-2.0)
spiffe/                  SPIRE Server / Agent configs, workload registration
docker/                  Dockerfiles: php-openswoole, php-spiffe, rabbitmq, keycloak, …
scripts/                 test, CI, security, and experiment drivers
docs/                    design notes, data-flow diagrams, thesis material
EXPERIMENTS.md           full experiment manual (multi-host lab)
```

---

## Prerequisites

| Tool | Version | Purpose |
|---|---|---|
| Docker + Compose v2 | recent | run the whole stack |
| PHP | `^8.3` | local tooling / composer scripts |
| Composer | 2.x | PHP dependencies |
| Python | `>=3.9` | experiment analysis (`scripts/experiments/requirements.txt`) |
| `openssl`, `jq`, `curl` | any | dev certs, health checks, smoke tests |

Everything runs in containers, so **Docker alone is enough to bring the stack up**.
PHP/Composer/Python are only needed to run tests and the analysis scripts on the host.

---

## Quick start

### 1. Clone & install

```bash
git clone https://github.com/SDPM-lab/zt-event-gateway.git
cd zt-event-gateway
cp .env.example .env          # then adjust as needed
composer install              # optional — only for host-side tooling
```

> `packages/php-spiffe` is bundled in-tree as a path-repo Composer package, and
> `sdpm-lab/php-lsvid` is pulled from [github.com/SDPM-lab/php-lsvid](https://github.com/SDPM-lab/php-lsvid)
> as a VCS dependency; `composer install` resolves both automatically.

### 2a. Baseline mode (no SPIFFE)

The fastest way to see the gateway + Saga working, with no identity plane:

```bash
SPIFFE_ENABLED=0 docker compose up -d rabbitmq eventstoredb gateway php-worker
curl -fsS http://localhost:8080/api/health && echo "  gateway OK"
```

### 2b. Full zero-trust stack

Brings up RabbitMQ, EventStoreDB, the **SPIRE Server/Agent + workload-registrar +
spiffe-watcher**, and the gateway + worker.

**First, generate the local dev SPIRE certs** (one-time; these are throwaway
credentials for the local `zt.local` trust domain and are intentionally *not*
committed — see [Security note](#security-note)):

```bash
bash spiffe/certs/gen-dev-certs.sh
```

Then bring the stack up:

```bash
docker compose up -d
# wait for SPIRE + watcher to become healthy
docker compose ps
docker exec zt-spiffe-watcher cat /tmp/spiffe-shared/meta.json | jq .x509_state
```

Then start the three downstream services (each is a self-contained compose stack
with its own SPIRE Agent):

```bash
docker compose -f Services/Order_service/docker-compose.yml      up -d
docker compose -f Services/Production_service/docker-compose.yml up -d
docker compose -f Services/User_service/docker-compose.yml       up -d
```

### 2c. Add the Keycloak layer (optional)

```bash
# Enable the OAuth2 client-credentials east-west layer + north-south JWT ingress
KEYCLOAK_ENABLED=1 COMPOSE_PROFILES=keycloak docker compose up -d
```

Keycloak listens on host port **8180**; the seeded realm is `zt` (see `docker/keycloak/`).

### 3. Smoke test — one full order

```bash
TRACE=smoke-$(date +%s)
curl -sS -X POST http://localhost:8080/api/orders \
  -H 'Content-Type: application/json' -H "X-Correlation-Id: $TRACE" \
  -d '{"userKey":"1","productList":[{"p_key":1,"amount":1}],"total":100}'
# expect: HTTP 202 + JSON containing trace_id

sleep 5
docker logs --tail 200 zt-php-worker 2>&1 | grep -E '✅ Saga Step 4|RollbackSaga' | tail -5
# pass: you see "✅ Saga Step 4: 訂單完成！" and no RollbackSaga for that trace
```

**Service endpoints**

| Service | URL | |
|---|---|---|
| Gateway | `http://localhost:8080/api/health` · `POST /api/orders` | ingress |
| Order-Service | `http://localhost:8082/api/health` | |
| Production-Service | `http://localhost:8083/api/health` | |
| User-Service | `http://localhost:8084/api/health` | |
| RabbitMQ management | `http://localhost:15672` | |
| EventStoreDB | `http://localhost:2113` | |
| Keycloak | `http://localhost:8180` (profile `keycloak`) | |

**Canonical ingress contract (`schema_version=1`)** — the gateway publishes a
fixed envelope and accepts common field aliases, normalizing them:

```json
{
  "schema_version": 1,
  "type": "gateway.request",
  "route": "OrderCreateRequestedEvent",
  "id": "trace-demo-001",
  "spiffe_id": "spiffe://zt.local/php-gateway",
  "spiffe_path": ["spiffe://zt.local/php-gateway"],
  "data": {
    "userKey": "1",
    "productList": [{ "p_key": 1, "amount": 2 }],
    "total": 100
  }
}
```

- `userKey` ← `user_id`, `customerId`, `customer_id`
- `productList` ← `product_list`; product `p_key` ← `productId`, `product_id`; `amount` ← `qty`, `quantity`
- `total` ← `amount`
- invalid JSON → `400` (no queue message); missing required fields → `422` (no queue message); untrusted `spiffe_id` → rejected without requeue

---

## Configuration

All runtime knobs live in [`.env.example`](./.env.example) — copy it to `.env`.
The file is heavily commented; the most important switches:

| Variable | Default | Meaning |
|---|---|---|
| `SPIFFE_ENABLED` | `1` | Master switch. `0` disables SPIFFE/LSVID/mTLS entirely. |
| `LSVID_ENABLED` | `1` | Enable LSVID minting/validation. |
| `LSVID_REQUIRED` | `1` | Fail-closed: require a valid LSVID (the worker and the order controller default to `1`, and `docker-compose.yml` sets it to `1` for the gateway and worker). |
| `SPIFFE_MTLS_ENABLED` | `0` | mTLS on downstream calls. |
| `KEYCLOAK_ENABLED` | `0` | OAuth2 client-credentials east-west layer. |
| `KEYCLOAK_INGRESS_ENABLED` | follows `KEYCLOAK_ENABLED` | North-south JWT validation (fail-closed). |

**Ablation combinations** (used by the thesis experiments):

| Configuration | Flags |
|---|---|
| Baseline | `SPIFFE_ENABLED=0` |
| LSVID only | `SPIFFE_ENABLED=1 LSVID_ENABLED=1 SPIFFE_MTLS_ENABLED=0` |
| mTLS only | `SPIFFE_ENABLED=1 LSVID_ENABLED=0 SPIFFE_MTLS_ENABLED=1` |
| Full zero-trust | `SPIFFE_ENABLED=1 LSVID_ENABLED=1 SPIFFE_MTLS_ENABLED=1` |
| + Keycloak | add `KEYCLOAK_ENABLED=1` |

> **Never commit `.env`.** It is git-ignored. Secrets (Keycloak client secrets,
> etc.) belong only in your local `.env`.

---

## Security note

This repository ships **no private keys**. The SPIRE Agent's x509pop attestation
certificates for the local `zt.local` trust domain are generated on your machine by:

```bash
bash spiffe/certs/gen-dev-certs.sh          # generate if missing
bash spiffe/certs/gen-dev-certs.sh --force  # rotate the agent leaf
```

This writes `agent-ca.{crt,key}.pem` and `agent.{crt,key}.pem` under
`spiffe/certs/`, which are `.gitignore`d so they are never committed. They are
**throwaway development credentials** for a local trust domain — do not reuse
them anywhere real. `.env` and any real secrets are likewise git-ignored.

---

## Testing

```bash
# Unit tests (envelope, consumers, Saga, LSVID, SHM)
composer test:unit

# Gateway E2E — lightweight, no SPIRE stack
composer gateway:e2e

# SPIFFE E2E + LSVID chain
composer spiffe:e2e
composer lsvid:e2e

# Full-architecture E2E: SPIRE + LSVID + Saga + security + perf
COMPOSE_PROFILES=zt composer arch:e2e

# SPIRE trust-plane integrity probe
COMPOSE_PROFILES=zt composer spiffe:verify

# CI drivers
composer ci:verify      # unit + gateway E2E loop (default)
composer ci:zt          # full zero-trust E2E
composer ci:baseline    # SPIFFE_ENABLED=0 baseline
composer ci:keycloak    # Keycloak profile E2E
```

The GitHub Actions pipeline (`.github/workflows/ci.yml`) fans out into
`unit-tests`, `e2e-baseline`, and `e2e-full-zt`.

---

## Reproducing the research

The thesis reports **four experiments**. There are two levels of reproduction:

- **Functional reproduction (single host)** — anyone can run the security matrix,
  the LSVID component-layer benchmark, and a functional Saga on one machine with
  Docker. Numbers will differ from the paper (single-host, shared CPU) but the
  behaviour is identical.
- **Performance reproduction (4-host lab)** — the published latency/throughput
  figures require the four-host topology (gateway + 3 services on separate hosts)
  described in [`EXPERIMENTS.md`](./EXPERIMENTS.md).

Install analysis dependencies once:

```bash
python3 -m pip install -r scripts/experiments/requirements.txt
```

| # | Experiment | Driver | Analysis |
|---|---|---|---|
| 1 | Performance, 5k/10k/20k orders | `scripts/experiments/run-dualmode-distributed.sh` (multi-host) | `analyze-dualmode-experiment.py` |
| 2 | LSVID component-layer latency & size | `composer bench:lsvid-size` | `scripts/experiments/` analyzers |
| 3 | CVE attack matrix (15 CVEs, see `scripts/security/CVE-MATRIX.md`) | `scripts/security/run-attack-matrix.sh` | `scripts/security/compare-stacks.py` |
| 4 | Fault-injection recovery | `scripts/experiments/fault-recovery-spire.sh` (and the `-linkerd` / `-vault` variants) | `scripts/experiments/analyze-fault-recovery.py` |

Example — the security CVE matrix on a single host:

```bash
docker compose up -d                                              # bring up the zero-trust stack
STACK=spiffe-keycloak bash scripts/security/run-attack-matrix.sh  # 15-CVE matrix against this stack
# results land in artifacts/sec-spiffe-keycloak-<timestamp>/ (raw/<stack>.csv + run.log)
```

`run-attack-matrix.sh --both [OUT_DIR]` runs the SPIFFE+Keycloak and Vault stacks
back to back; then compare them with
`python3 scripts/security/compare-stacks.py --in <OUT_DIR>`.

See [`EXPERIMENTS.md`](./EXPERIMENTS.md) for the full preflight checklist,
host↔service mapping, and step-by-step run/analyze flow for every experiment.

---

## Troubleshooting

**SPIRE Agent / PostgreSQL unhealthy on some hosts (AppArmor blocks UDS bind)**

The SPIRE Agent and PostgreSQL bind a unix domain socket; a restrictive host
AppArmor profile makes them crash-loop. Add a compose override:

```yaml
# docker-compose.override.yml
services:
  spire-agent:
    security_opt: ["apparmor:unconfined"]
```

**SPIRE Agent crash-loops with `unknown authority` after restarting the server**

A server CA rotation (or a `docker compose down` that recreates the server)
invalidates the agent's cached trust bundle. Either wipe the agent data volume,
or restart the server without tearing it down:

```bash
# restart the server without invalidating agents
docker compose up -d --no-deps --force-recreate spire-server
# or, wipe the agent's cached bundle
docker compose rm -sf spire-agent && docker volume rm <project>_spire-agent-data
```

**Stale containers after switching branches**

After `git checkout` + `git pull`, the **first** docker command on each host must
be `docker compose down` before `up -d`; otherwise Compose reuses old containers
running stale code/env.

**Smoke order stalls at Saga Step 1**

Usually a stale downstream build, SPIRE not yet ready, or missing DB seed data.
Confirm all four `/api/health` endpoints return `200` and the watcher SHM is
populated before load-testing.

**Keep RabbitMQ consumer prefetch at 1**

`bin/worker.php` sets `basic_qos(prefetch=1)` deliberately — raising it inflates
tail latency and skews the p99 comparisons the thesis relies on.

**Inspect live state**

```bash
docker compose ps                                  # health of every service
docker logs -f zt-php-worker                       # Saga step-by-step trace
docker exec zt-spiffe-watcher cat /tmp/spiffe-shared/meta.json | jq   # SVID freshness
docker exec zt-rabbitmq rabbitmqctl list_queues name messages consumers
```

---

## Key environment variables

| Variable | Default | Description |
|---|---|---|
| `GATEWAY_HOST` / `GATEWAY_PORT` | `0.0.0.0` / `8080` | OpenSwoole HTTP bind |
| `AMQP_HOST` … `REQUEST_ROUTING_KEY` | see `.env.example` | RabbitMQ connection + topology |
| `SPIFFE_ENABLED` | `1` | master SPIFFE/LSVID/mTLS switch |
| `SPIFFE_ID` | `spiffe://zt.local/php-gateway` | this workload's SPIFFE ID |
| `SPIFFE_ENDPOINT_SOCKET` | `unix:/run/spire/sockets/agent.sock` | SPIRE Agent UDS |
| `SPIFFE_SHM_DIR` | `/tmp/spiffe-shared` | SHM directory (seqlock) |
| `LSVID_ENABLED` / `LSVID_REQUIRED` | `1` / `1` | LSVID enable / fail-closed |
| `SPIFFE_MTLS_ENABLED` | `0` | downstream mTLS |
| `DOWNSTREAM_SPIFFE_ID` | `''` | LSVID audience |
| `KEYCLOAK_ENABLED` | `0` | OAuth2 layer master switch |
| `ORDER/PRODUCTION/USER_SERVICE_HOST/PORT` | `localhost:8082/8083/8084` | downstream services |

The full annotated list (Keycloak, watcher tuning, E2E/CI knobs) is in
[`.env.example`](./.env.example).

---

## License & citation

Licensed under the [MIT License](./LICENSE). The bundled `packages/php-lsvid`
package is licensed under Apache-2.0 (see `packages/php-lsvid/LICENSE`).

> The copyright holder in `LICENSE` is set to *SDPM Lab, National Kaohsiung
> Normal University* — edit it to your name/institution before publishing.

If you use this work in academic research, please cite the accompanying thesis
on zero-trust event-driven gateways with SPIFFE + Keycloak + LSVID.
