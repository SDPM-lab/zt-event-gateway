# zt-event-gateway

[English](./README.md) | **繁體中文**

> 以 **SPIFFE/SPIRE** 工作負載身分、**巢狀 LSVID** 身分鏈，與 **Saga** 編排的
> RabbitMQ 管線為基礎，打造的零信任、事件驅動分散式交易 API Gateway。

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
![PHP](https://img.shields.io/badge/PHP-%5E8.3-777bb4)
![SPIRE](https://img.shields.io/badge/SPIRE-1.12-blue)

本儲存庫為碩士論文的參考實作，論文比較在事件驅動微服務 Gateway 中，
**SPIFFE + Keycloak + LSVID** 與 **HashiCorp Vault PKI** 基準線兩種服務間身分方案。

---

## 目錄

- [系統架構](#系統架構)
- [儲存庫結構](#儲存庫結構)
- [環境需求](#環境需求)
- [快速開始](#快速開始)
- [設定](#設定)
- [安全性說明](#安全性說明)
- [測試](#測試)
- [重現研究實驗](#重現研究實驗)
- [疑難排解](#疑難排解)
- [關鍵環境變數](#關鍵環境變數)
- [授權與引用](#授權與引用)

---

## 系統架構

單一入口 Gateway 透過 HTTP 接收訂單，將其封裝為帶有 SPIFFE 身分與新鑄
LSVID 的 canonical envelope，並發佈到 RabbitMQ。Worker 消費事件並在三個下游
服務間驅動分散式 Saga（建立訂單 → 扣庫存 → 錢包扣款 → 確認），失敗時執行
補償交易。

```
Client ──HTTP──▶ Gateway (OpenSwoole :8080)
                   │  鑄造 LSVID L0，發佈 canonical envelope
                   ▼
              RabbitMQ (events exchange ─▶ order_queue)
                   │
                   ▼
              php-worker ── RequestConsumer → EventConsumer → OrderSaga
                   │  驗證 envelope + SPIFFE 信任域 + LSVID 鏈
                   │  擴展 LSVID L1 → L2，注入 mTLS
                   ├──▶ Order-Service      (:8082)
                   ├──▶ Production-Service (:8083)
                   └──▶ User-Service       (:8084)

身分平面:  SPIRE Server ─▶ SPIRE Agent ─▶ spiffe-watcher ─▶ SHM (seqlock)
                                                            ▲
                                    Gateway / Worker 於此讀取 SVID + bundle
```

**LSVID 巢狀簽章鏈**

```
Gateway 鑄造 L0 (iss=gateway, aud=worker)
  → Worker 擴展為 L1 (nested=L0, iss=worker, aud=worker)
    → SpiffeLsvidFilter 擴展為 L2 (nested=L1, aud=downstream-service)
      → 下游服務驗證完整鏈 L0 → L1 → L2
```

完整的元件職責表與請求生命週期，請見 [`CLAUDE.md`](./CLAUDE.md)。

---

## 儲存庫結構

```
bin/
  gateway.php            OpenSwoole HTTP 伺服器 — 入口、L0 LSVID 鑄造
  worker.php             RabbitMQ 消費者 — LSVID 驗證、Saga 分派
  spiffe-watcher.php     SPIFFE SVID 輪換常駐程式 + SHM 寫入
  keycloak-watcher.php   Keycloak service-account token + JWKS 預熱（選用）
src/
  EventBus.php  Saga.php  HandlerScanner.php  QueueTopology.php
  MessageQueue/  Worker/  Ingress/  EventStore/
  Spiffe/                SPIFFE/SPIRE 整合（SHM、TLS、Source、LSVID）
  Keycloak/              OAuth2 client-credentials 層（選用）
anser-gateway/           HTTP controllers、filters（SpiffeLsvidFilter）、路由
Sagas/OrderSaga.php      訂單 Saga（7 個 event handler）
Event-Driven/Events/     10 個事件類別
Services/                Order / Production / User 服務（併入 in-tree）
  Order_service/         各自帶有 docker-compose.yml + SPIRE Agent
  Production_service/
  User_service/
packages/
  php-spiffe/            SPIFFE Workload API client（內含）
  php-lsvid/             LSVID signer / validator（內含，Apache-2.0）
spiffe/                  SPIRE Server / Agent 設定、workload 註冊
docker/                  Dockerfiles：php-openswoole、php-spiffe、rabbitmq、keycloak…
scripts/                 測試、CI、安全性、實驗驅動腳本
docs/                    設計筆記、資料流圖、論文素材
EXPERIMENTS.md           完整實驗手冊（多主機實驗環境）
```

---

## 環境需求

| 工具 | 版本 | 用途 |
|---|---|---|
| Docker + Compose v2 | 近期版本 | 執行整個技術棧 |
| PHP | `^8.3` | 本機工具 / composer 腳本 |
| Composer | 2.x | PHP 相依套件 |
| Python | `>=3.9` | 實驗分析（`scripts/experiments/requirements.txt`） |
| `openssl`、`jq`、`curl` | 任意 | dev 憑證、健康檢查、smoke test |

所有元件都在容器內執行，因此 **只要有 Docker 就能把整個技術棧啟動起來**。
PHP／Composer／Python 僅在本機執行測試與分析腳本時才需要。

---

## 快速開始

### 1. Clone 與安裝

```bash
git clone https://github.com/SDPM-lab/zt-event-gateway.git
cd zt-event-gateway
cp .env.example .env          # 再依需要調整
composer install              # 選用 — 僅本機工具需要
```

> `packages/php-spiffe` 以 path-repo Composer 套件形式內含於樹狀結構中，而
> `sdpm-lab/php-lsvid` 則以 VCS 依賴形式從
> [github.com/SDPM-lab/php-lsvid](https://github.com/SDPM-lab/php-lsvid) 取得；
> `composer install` 會自動解析兩者。

### 2a. 基準模式（無 SPIFFE）

想最快看到 Gateway + Saga 運作、且不啟動身分平面：

```bash
SPIFFE_ENABLED=0 docker compose up -d rabbitmq eventstoredb gateway php-worker
curl -fsS http://localhost:8080/api/health && echo "  gateway OK"
```

### 2b. 完整零信任技術棧

會啟動 RabbitMQ、EventStoreDB、**SPIRE Server/Agent + workload-registrar +
spiffe-watcher**，以及 Gateway + Worker。

**首先產生本機 dev SPIRE 憑證**（一次性；這些是本機 `zt.local` 信任域的
拋棄式憑證，刻意 *不* 提交進版控 — 見[安全性說明](#安全性說明)）：

```bash
bash spiffe/certs/gen-dev-certs.sh
```

接著啟動技術棧：

```bash
docker compose up -d
# 等待 SPIRE + watcher 變為 healthy
docker compose ps
docker exec zt-spiffe-watcher cat /tmp/spiffe-shared/meta.json | jq .x509_state
```

再啟動三個下游服務（各自為獨立的 compose stack，帶有自己的 SPIRE Agent）：

```bash
docker compose -f Services/Order_service/docker-compose.yml      up -d
docker compose -f Services/Production_service/docker-compose.yml up -d
docker compose -f Services/User_service/docker-compose.yml       up -d
```

### 2c. 加上 Keycloak 層（選用）

```bash
# 啟用 OAuth2 client-credentials 東西向層 + 南北向 JWT 入口驗證
KEYCLOAK_ENABLED=1 COMPOSE_PROFILES=keycloak docker compose up -d
```

Keycloak 監聽主機埠 **8180**；預先建立的 realm 為 `zt`（見 `docker/keycloak/`）。

### 3. Smoke test — 跑一張完整訂單

```bash
TRACE=smoke-$(date +%s)
curl -sS -X POST http://localhost:8080/api/orders \
  -H 'Content-Type: application/json' -H "X-Correlation-Id: $TRACE" \
  -d '{"userKey":"1","productList":[{"p_key":1,"amount":1}],"total":100}'
# 預期：HTTP 202 + 含 trace_id 的 JSON

sleep 5
docker logs --tail 200 zt-php-worker 2>&1 | grep -E '✅ Saga Step 4|RollbackSaga' | tail -5
# 通過條件：看到「✅ Saga Step 4: 訂單完成！」，且該 trace 沒有 RollbackSaga
```

**服務端點**

| 服務 | URL | |
|---|---|---|
| Gateway | `http://localhost:8080/api/health` · `POST /api/orders` | 入口 |
| Order-Service | `http://localhost:8082/api/health` | |
| Production-Service | `http://localhost:8083/api/health` | |
| User-Service | `http://localhost:8084/api/health` | |
| RabbitMQ 管理介面 | `http://localhost:15672` | |
| EventStoreDB | `http://localhost:2113` | |
| Keycloak | `http://localhost:8180`（profile `keycloak`） | |

**Canonical 入口契約（`schema_version=1`）** — Gateway 發佈固定格式的
envelope，並接受常見欄位別名後正規化：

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

- `userKey` ← `user_id`、`customerId`、`customer_id`
- `productList` ← `product_list`；商品 `p_key` ← `productId`、`product_id`；`amount` ← `qty`、`quantity`
- `total` ← `amount`
- 無效 JSON → `400`（不進佇列）；缺必填欄位 → `422`（不進佇列）；不受信任的 `spiffe_id` → 拒絕且不 requeue

---

## 設定

所有執行期開關都在 [`.env.example`](./.env.example) — 複製為 `.env`。
該檔有詳盡註解；最重要的開關：

| 變數 | 預設 | 意義 |
|---|---|---|
| `SPIFFE_ENABLED` | `1` | 主開關。設為 `0` 完全停用 SPIFFE/LSVID/mTLS。 |
| `LSVID_ENABLED` | `1` | 啟用 LSVID 鑄造／驗證。 |
| `LSVID_REQUIRED` | `0` | Fail-closed：強制要求有效 LSVID。 |
| `SPIFFE_MTLS_ENABLED` | `0` | 下游呼叫啟用 mTLS。 |
| `KEYCLOAK_ENABLED` | `0` | OAuth2 client-credentials 東西向層。 |
| `KEYCLOAK_INGRESS_ENABLED` | 跟隨 `KEYCLOAK_ENABLED` | 南北向 JWT 驗證（fail-closed）。 |

**消融實驗組合**（論文實驗使用）：

| 組態 | 旗標 |
|---|---|
| 基準線 | `SPIFFE_ENABLED=0` |
| 僅 LSVID | `SPIFFE_ENABLED=1 LSVID_ENABLED=1 SPIFFE_MTLS_ENABLED=0` |
| 僅 mTLS | `SPIFFE_ENABLED=1 LSVID_ENABLED=0 SPIFFE_MTLS_ENABLED=1` |
| 完整零信任 | `SPIFFE_ENABLED=1 LSVID_ENABLED=1 SPIFFE_MTLS_ENABLED=1` |
| + Keycloak | 加上 `KEYCLOAK_ENABLED=1` |

> **切勿提交 `.env`。** 它已被 git-ignore。機密（Keycloak client secret 等）
> 只應存在於你本機的 `.env`。

---

## 安全性說明

本儲存庫 **不含任何私鑰**。本機 `zt.local` 信任域的 SPIRE Agent x509pop
證明憑證，由以下腳本在你的機器上產生：

```bash
bash spiffe/certs/gen-dev-certs.sh          # 若不存在則產生
bash spiffe/certs/gen-dev-certs.sh --force  # 重新簽發 agent leaf
```

這會在 `spiffe/certs/` 下寫入 `agent-ca.{crt,key}.pem` 與 `agent.{crt,key}.pem`，
它們皆已 `.gitignore`，因此永不會被提交。這些是本機信任域的 **拋棄式開發憑證** —
請勿在任何真實環境重複使用。`.env` 與任何真實機密同樣已被 git-ignore。

---

## 測試

```bash
# 單元測試（envelope、consumers、Saga、LSVID、SHM）
composer test:unit

# Gateway E2E — 輕量、不啟動 SPIRE 技術棧
composer gateway:e2e

# SPIFFE E2E + LSVID 鏈
composer spiffe:e2e
composer lsvid:e2e

# 完整架構 E2E：SPIRE + LSVID + Saga + 安全性 + 效能
COMPOSE_PROFILES=zt composer arch:e2e

# SPIRE 信任平面完整性探測
COMPOSE_PROFILES=zt composer spiffe:verify

# CI 驅動
composer ci:verify      # 單元 + gateway E2E 迴圈（預設）
composer ci:zt          # 完整零信任 E2E
composer ci:baseline    # SPIFFE_ENABLED=0 基準線
composer ci:keycloak    # Keycloak profile E2E
```

GitHub Actions pipeline（`.github/workflows/ci.yml`）分為
`unit-tests`、`e2e-baseline`、`e2e-full-zt` 三個 job。

---

## 重現研究實驗

論文共報告 **四個實驗**。重現分為兩個層級：

- **功能重現（單主機）** — 任何人都能在一台裝有 Docker 的機器上執行安全性
  矩陣、LSVID 元件層基準測試與功能性 Saga。數值會與論文不同（單主機、共用
  CPU），但行為完全一致。
- **效能重現（4 主機實驗環境）** — 論文發表的延遲／吞吐量數據需要
  [`EXPERIMENTS.md`](./EXPERIMENTS.md) 描述的四主機拓撲（Gateway + 3 個服務
  分別在獨立主機上）。

先安裝一次分析相依套件：

```bash
python3 -m pip install -r scripts/experiments/requirements.txt
```

| # | 實驗 | 驅動腳本 | 分析 |
|---|---|---|---|
| 1 | 效能，5k/10k/20k 訂單 | `scripts/experiments/run-dualmode-distributed.sh`（多主機） | `analyze-dualmode-experiment.py` |
| 2 | LSVID 元件層延遲與大小 | `composer bench:lsvid-size` | `scripts/experiments/` 分析器 |
| 3 | CVE 攻擊矩陣（17 類別） | `scripts/security/run-zt-cve-experiment.sh` | `scripts/security/compare-stacks.py` |
| 4 | 故障注入恢復 | `scripts/experiments/chaos/` 驅動 | `scripts/experiments/compare-fault-recovery.py` |

範例 — 在單主機上執行安全性 CVE 矩陣：

```bash
docker compose up -d                              # 啟動零信任技術棧
bash scripts/security/run-zt-cve-experiment.sh    # 17 類別，50 變體
# 結果落在 artifacts/sec-zt-cve-<timestamp>/
```

每個實驗完整的 preflight 檢查清單、主機↔服務對應，與逐步執行／分析流程，
請見 [`EXPERIMENTS.md`](./EXPERIMENTS.md)。

---

## 疑難排解

**部分主機上 SPIRE Agent / PostgreSQL 不 healthy（AppArmor 擋 UDS bind）**

SPIRE Agent 與 PostgreSQL 會 bind unix domain socket；限制性的主機 AppArmor
profile 會讓它們 crash-loop。加上 compose override：

```yaml
# docker-compose.override.yml
services:
  spire-agent:
    security_opt: ["apparmor:unconfined"]
```

**重啟 server 後 SPIRE Agent 出現 `unknown authority` crash-loop**

Server CA rotation（或 `docker compose down` 重新建立 server）會讓 Agent
快取的 trust bundle 失效。可清除 agent data volume，或不拆掉直接重啟 server：

```bash
# 不使 agent 失效地重啟 server
docker compose up -d --no-deps --force-recreate spire-server
# 或清除 agent 的快取 bundle
docker compose rm -sf spire-agent && docker volume rm <project>_spire-agent-data
```

**切分支後殘留舊容器**

`git checkout` + `git pull` 之後，每台主機的 **第一個** docker 指令必須是
`docker compose down`，再 `up -d`；否則 Compose 會 reuse 跑著舊 code／舊 env
的容器。

**Smoke 訂單卡在 Saga Step 1**

通常是下游 build 過舊、SPIRE 尚未 ready，或缺 DB seed 資料。在壓測前，先確認
四個 `/api/health` 都回 `200` 且 watcher SHM 已填入。

**RabbitMQ consumer prefetch 維持 1**

`bin/worker.php` 刻意設定 `basic_qos(prefetch=1)` — 調高會放大尾端延遲，
扭曲論文倚賴的 p99 對比。

**檢視即時狀態**

```bash
docker compose ps                                  # 每個服務的健康狀態
docker logs -f zt-php-worker                       # Saga 逐步 trace
docker exec zt-spiffe-watcher cat /tmp/spiffe-shared/meta.json | jq   # SVID 新鮮度
docker exec zt-rabbitmq rabbitmqctl list_queues name messages consumers
```

---

## 關鍵環境變數

| 變數 | 預設 | 說明 |
|---|---|---|
| `GATEWAY_HOST` / `GATEWAY_PORT` | `0.0.0.0` / `8080` | OpenSwoole HTTP bind |
| `AMQP_HOST` … `REQUEST_ROUTING_KEY` | 見 `.env.example` | RabbitMQ 連線 + 拓撲 |
| `SPIFFE_ENABLED` | `1` | SPIFFE/LSVID/mTLS 主開關 |
| `SPIFFE_ID` | `spiffe://zt.local/php-gateway` | 本工作負載的 SPIFFE ID |
| `SPIFFE_ENDPOINT_SOCKET` | `unix:/run/spire/sockets/agent.sock` | SPIRE Agent UDS |
| `SPIFFE_SHM_DIR` | `/tmp/spiffe-shared` | SHM 目錄（seqlock） |
| `LSVID_ENABLED` / `LSVID_REQUIRED` | `1` / `0` | LSVID 啟用 / fail-closed |
| `SPIFFE_MTLS_ENABLED` | `0` | 下游 mTLS |
| `DOWNSTREAM_SPIFFE_ID` | `''` | LSVID audience |
| `KEYCLOAK_ENABLED` | `0` | OAuth2 層主開關 |
| `ORDER/PRODUCTION/USER_SERVICE_HOST/PORT` | `localhost:8082/8083/8084` | 下游服務 |

完整的註解清單（Keycloak、watcher 調校、E2E/CI 開關）在
[`.env.example`](./.env.example)。

---

## 授權與引用

採用 [MIT License](./LICENSE) 授權。內含的 `packages/php-lsvid` 套件採
Apache-2.0 授權（見 `packages/php-lsvid/LICENSE`）。

> `LICENSE` 中的著作權人設為 *SDPM Lab, National Kaohsiung Normal University* —
> 發佈前請改成你的姓名／機構。

若你在學術研究中使用本作品，請引用隨附的碩士論文（以 SPIFFE + Keycloak +
LSVID 為基礎的零信任事件驅動 Gateway）。
