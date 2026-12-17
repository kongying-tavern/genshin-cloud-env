# Java → Rust 后端迁移研究

> 本文回答三个问题：Rust 后端怎么接进本仓库现有的容器栈、与 Java 侧有哪些配置和功能上的差异、以及上线怎么自动化。线上资源分配尚未确定，先把不依赖资源的部分做完并验证。

## 0. 结论速览

- **拓扑上可以直接复用现有栈**：Rust 后端是单进程（镜像内监听 80），同时挂 `gsapi-api`（PostgreSQL）与 `gsapi-img`（Redis / MinIO）两个网络，不需要 Nacos，也不需要网关——鉴权、访问策略、限流、Socket.IO 推送都在进程内。本仓库新增 `services/api-rust` 编排与 `cargo make app-rust*` 任务。
- **镜像只拉取、不构建**：镜像由 `kongying-tavern/genshin-cloud-rust` 的 CI 推到 GHCR，目标机器只做 `docker pull` + `compose up`（远程机器禁止编译，见该仓库 AGENTS.md 2026-12-17 规则）。
- **共用同一个库是低风险的**：Rust 的迁移链对 Java 建出的库基本是 no-op（见 §2.1），两套后端可以并行跑在同一个 PostgreSQL / Redis / MinIO 上做预演。
- **最大的功能缺口已有补丁**：Java `dev-single` 已上线的 **DSP 数据防护** 在 Rust 侧原本完全缺失，现已逐字节移植（fork PR langyo/genshin-cloud-rust#186，见 §4.1）；其余为有意偏离（token 不互通、WS 握手鉴权、不提供 route / punctuate 域）。
- **上线模型**：先并行预演、再用反代切流、Java 栈保留随时回退（§5）；自动化触发链路为 GHCR 镜像推送 → GitHub Actions 经 SSH 调用本仓库 `scripts/deploy-rust.sh`（§6）。

## 1. 两套栈的拓扑对照

| | Java（`services/api`） | Rust（`services/api-rust`） |
| --- | --- | --- |
| 进程 | `api-builder`（Maven 构建）→ `api-gateway`（Spring Cloud Gateway）+ `api-core` | 单容器 `gsapi-api-rust`（axum，tini 转发 SIGTERM） |
| 鉴权边界 | 网关校验 JWT（JWKS 来自 api-core），把 `userName / Authorities / userId` 写成请求头转给 api-core；api-core 自身 permitAll，只绑回环 | 进程内校验 JWT（`Authorization: Bearer`）；对外直接暴露 |
| 配置来源 | Nacos + 构建期渲染进镜像的 yml（`services/api/templates`） | 全部环境变量，容器启动时注入（改配置 = 重建容器） |
| 服务发现 | Nacos | 无（单进程） |
| 网络 | `gsapi-api` + `gsapi-img` | 同左 |
| 对外端口 | `GATEWAY_PORT=11080`（网关），`API_PORT=11081` 仅回环 | `RUST_PORT=11082` → 容器 **8080**（非特权端口；镜像以 uid 10001 运行，绑 80 依赖 Docker 默认的 `ip_unprivileged_port_start=0`，podman / rootless 下会 EACCED） |
| 健康检查 | 无（靠 Nacos 就绪） | `GET /.well-known/jwks.json`（纯计算探针，不依赖 DB / Redis） |
| WebSocket | 网关 `lb:ws://api-ws`，Socket.IO 上下文 `/ws`，匿名可连 | socketioxide 兼容通道，默认 `/ws`，**握手要求 token** |

镜像构建链路（上游仓库 `.github/workflows/docker.yml`）：master push → `latest` + `sha-<短哈希>`；`vX.Y.Z` tag → `X.Y.Z` / `X.Y` / `X` / `latest`；PR 只构建不推送；**只有官方仓库发布镜像**（fork 上 `GITHUB_TOKEN` 没有组织包写权限）。

## 2. 共享基础设施映射

### 2.1 PostgreSQL（dataenv 栈，`postgresql:5432`，schema `genshin_map`）

Rust 不建自己的库，直接复用 Java 的 schema；`DB_*` 由编排映射到 `PGSQL_USER / PGSQL_PASS / PGSQL_DB / PGSQL_SCHEMA`。

Rust 的迁移链（`packages/migration`，sea-orm-migration）对 Java 存量库的实际行为：

| 迁移 | 对 Java 已建库的效果 |
| --- | --- |
| `m20260927_000001_baseline` | 建 `seaql_migrations` 状态表；24 张表 `CREATE TABLE IF NOT EXISTS`（已有表 no-op）；应用 `scripts/indexes_dev.sql` 的性能索引（`IF NOT EXISTS`）。**全新库才会带上 sea-orm 推断的外键**，存量表不动 |
| `m20261001_000001_marker_visibility_index` | 新增 `marker(del_flag, hidden_flag)` 复合索引（服务最热的可见性过滤读路径） |
| `m20261023_000001_drop_parent_fk` | `DROP CONSTRAINT IF EXISTS` 四张表的 `parent_id` 自引用外键。迁移文件注释明确：**Java 线上库本来就没有这条约束**，对存量库是 no-op |
| `m20261129_000001_oauth_client_details` | 按 Java DDL `CREATE TABLE IF NOT EXISTS oauth_client_details`，已有表 no-op |

结论：对线上库跑 `up` 的净效果 ≈ 一张状态表 + 两个索引。仍然遵守纪律：**先 `pg_dump` 并记录基线行数，先用 `cargo make app-rust-migrate-status` 只读看一眼**，再执行 `app-rust-migrate`。迁移任务用的是镜像内的 `_migration` 二进制，需要包含该二进制的镜像（上游 `feat/deploy-trigger` 之后的构建；旧镜像里只有 `_router`）。

### 2.2 Redis（img-minio 栈，`redis:6379`）

与 Java API、`img2webp` 共用同一个实例。Rust 用的键前缀是 `jwt:access:` / `jwt:refresh:`（会话）、`rl:`（限流）、`login_fail:`、`item:` / `marker:`（BinaryMD5 缓存）、`binmd5:`（档案分页缓存，固定在 1 号库），与 img2webp 的 `MINIO_BUCKET_NOTIFY:IMAGE` 列表不冲突。`RUST_REDIS_REQUIRED=true`（默认）时 Redis 不可达则启动失败（fail-closed），编排里的 `depends_on: redis healthy` 保证启动顺序。

### 2.3 MinIO（img-minio 栈，`minio:9000`）

- 凭据：复用 `minio-init` 创建的 service account（`MINIO_KEY / MINIO_SECRET`，策略 `uploadService.json`）。
- 桶：Rust 启动时检查 `images` 与 `bz2doc` 两个桶，不存在就创建并设匿名读策略。Java 栈只有 `images`，所以 **Rust 首次启动会在 MinIO 里多建一个 `bz2doc` 桶**（代码里没有任何地方用它，属于历史遗留，无害；介意的话可在 `minio-init` 里预建）。
- 公网地址：Rust 回写 `fileUrl` 时用 `MINIO_PUBLIC_BASE_URL` + `/<bucket>/<key>`。Java 的 `MINIO_URL_TEMPLATE=http://<proxy>/[[fullPath]]` 里 `[[fullPath]]` 就是 `bucket/path`，所以 `MINIO_PUBLIC_BASE_URL` = 模板去掉 `/[[fullPath]]` 后缀，两者指向同一个 `img-minio-proxy`（nginx + lua 的 webp 回退链照常生效）。
- 上传契约一致（对象键 = 客户端 `filePath`，同路径复用），`img2webp` 的事件触发不需要改。
- **运维风险（Java 栈既有）**：`services/img-minio/compose/server.Dockerfile` 与 `init.Dockerfile` 固定引用的 `quay.io/minio/minio:RELEASE.2025-04-22T22-12-26Z` / `quay.io/minio/mc:RELEASE.2024-01-05T05-04-32Z` 在上游已不存在（2026-12-17 实测：quay.io 返回 401 / `no such manifest`，Docker Hub 的 `minio/minio` 仓库 404）。线上已有容器照常运行，但**在新机器上 `img-minio` 栈已无法从零构建**。上线 Rust 前请确认目标机器已归档 `gsapi/minio` / `gsapi/minio-init` 镜像（`docker save`），或选定一个可信的 MinIO 镜像来源后更新这两个 Dockerfile——这是镜像来源的信任决策，本文不替维护者选。

### 2.4 不再需要的东西

Nacos（配置中心 + 服务发现）与 Spring Cloud Gateway。网关承担的 JWT 校验、`env` 环境校验、按角色的 URL 放行（`authoritiesFilter`）在 Rust 侧由进程内的鉴权中间件与访问策略承担，语义有意对齐而不是逐字复刻（见上游 `docs/zh-Hans/guides/sync-with-java-roadmap.md`）。

## 3. 配置映射（Java → Rust）

| Java（Nacos / 模板） | Rust（环境变量） | 说明 |
| --- | --- | --- |
| `spring.datasource.*` | `DB_HOST=postgresql` `DB_PORT=5432` `DB_USERNAME/DB_PASSWORD/DB_DATABASE/DB_SCHEMA` | 同一套 `PGSQL_*` |
| Redis（`img-minio` 的 `redis`） | `REDIS_HOST=redis` `REDIS_PORT=6379` `REDIS_REQUIRED` | 无密码实例与 Java 一致 |
| `image.minio.endpoint/key/secret` | `MINIO_BASE_URL=http://minio:9000` `MINIO_ACCESS_KEY/MINIO_SECRET_KEY` | 同一 service account |
| `image.minio.static-url-template` | `MINIO_PUBLIC_BASE_URL` | 见 §2.3 |
| `image.minio.bucket` | 固定 `images` | Rust 代码里硬编码 |
| OAuth2 JKS（`oauth2.jks`，RSA 对 + kid） | `JWT_SECRET`（HS256）或 `JWT_RSA_PRIVATE_KEY_PEM`（RS256） | **密钥体系不同，token 不互通**（§4.2） |
| 网关 `env` 校验 / `JwtAccessToken.env` | `APP_ENV` | 登录响应 `env` 字段；生产填 `prod` |
| `dsp.*`（`application-dsp.yml`） | `DSP_*` 同名变量 | 编排已透传，等 Rust DSP 落地即生效（§4.1） |
| 网关 `passFilter` 匿名 WS | `WS_AUTH_REQUIRED`（默认 true）、`WS_SOCKETIO_PATH=/ws` | §4.3 |
| — | `TRUST_PROXY_HEADERS` | nginx 反代后必须 true，否则访问策略拿到反代地址 |
| — | `CORS_ALLOW_ORIGIN` | Java 没有 CORS 配置（同源 / 反代部署）；Rust 默认同样不发 |
| — | `ICON_PROXY_BASE` | Rust 独有的图标代理改写，留空 = 关闭，与 Java 行为一致 |
| — | `CDN_UPSTREAM` | Rust 自带 `/cdn/*` 反代，默认上游与前端静态站一致 |
| — | `LOG_DIR=/data/logs` → `${DATA_DIR}/api-rust/logs` | 同时写 stderr（`docker logs`） |

完整变量说明见 `.env.example` 的「Rust 后端」段与上游 README「环境变量」表。

## 4. 功能缺口与风险清单

按对切流的影响排序。

### 4.1 DSP 数据防护 —— 阻塞项

Java `dev-single` 已合入（PR #242）并在本仓库模板里预留了配置：登录 / 刷新成功时给白名单角色（`ADMIN / MAP_MANAGER / MAP_BETA`）下发两个 HMAC-SHA256 签名 Cookie（`{prefix}Payload=uid=<uid>&exp=<exp>` 与 `{prefix}Sign=<hex>`），CDN 边缘函数据此放行受保护资源，再把校验结论用回流密钥签名回调 `POST /dsp/verify` 复核。**Rust 侧原本没有 DSP 代码**——不补上的话切流后管理员拿不到 DSP 凭证，受保护资源会被边缘拒绝。**现状：已移植**（fork PR langyo/genshin-cloud-rust#186，待合入官方 master 后随镜像发布）；本仓库的 `services/api-rust` 编排已把 `.env` 里的 `DSP_*` 原样透传，镜像支持后无需再改编排。`DSP_SIGNING_SECRET_KEY` 留空即关闭（`/dsp/verify` 404、不下发），非空则启动期逐项校验、任一不合法拒绝启动。

移植规格（协议逐字节对齐，Rust 侧分支 `feat/dsp`）：

- 载荷规范形态 `uid=<1..16 位>&exp=<1..12 位>`，整串匹配；uid ≤ 2^53-1，exp < 10^11（拦「秒写成毫秒」）。
- 第一段签名 `Sign = hex(HMAC-SHA256(DSP_SIGNING_SECRET_KEY, payload))`；第二段（边缘回流）待签串 `payload + "\n" + timestamp 原文`，密钥按 `kid mod 槽位数` 取 `DSP_EDGE_TOKENS` 对应项；签名常量时间比较，形态必须 64 位小写 hex。
- `/dsp/verify` 判定顺序：字段齐全 → kid 范围 → 时间窗（`DSP_EDGE_CALLBACK_WINDOW_SECONDS`）→ 第二段签名 → 载荷结构 → 过期容差（`DSP_EDGE_TICKET_TOLERANCE_SECONDS`）→ 业务判定；全部拒绝路径 403 + `Cache-Control: no-store`，成功 200 空体。
- 启用开关：`DSP_SIGNING_SECRET_KEY` 非空即启用，启动期校验全部 `DSP_*`（密钥 ≥ 32 字节、槽位互不重复且不等于签发密钥、角色 code 真实存在、RFC 4231 自检），任一不合法拒绝启动；留空 = 关闭（`/dsp/verify` 404，不下发 Cookie）。
- 签发失败只记 warn，不影响登录；签发成功写一条 `DSP_ISSUE` 操作日志（含 sign / exp / traceTag）。

**一个需要拍板的设计张力**：Java 的 DSP 设计前提是「凭证寿命 ≥ access_token 有效期（Java 为 1800 秒）」，否则凭证先过期、token 还活着，前端收不到 401 就不会刷新，用户卡在边缘 403。Rust 侧 access token 有意放宽到 **15 天**（JWT 加固迭代的决定）。切到 Rust 后要么把 `DSP_SIGNING_EXPIRY_SECONDS` 同步放大到 ≥ 15 天（1,296,000 秒，上限 365 天；代价是爬虫保存 Cookie 后的可用窗口同比放大），要么让前端在边缘 403 时也触发刷新。这需要维护者在 DSP 上线前决定。

### 4.2 Token 不互通 —— 切流即全员重新登录

Java 的 token 由 Spring OAuth2 用 JKS 里的 RSA 对签发，声明是 `user_name / userId / authorities / env`，有效期 1800 秒；Rust 的 token 声明是 `sub / jti / iss=genshin-cloud / aud=genshin-map / token_type`，校验时强制 iss / aud，还会查 Redis 会话键。**即使把 JKS 里的 RSA 私钥导出成 PEM 给 Rust，Java 签发的存量 token 在 Rust 侧也验不过**。切流那一刻所有用户（含 refresh token）失效，需要重新登录。这是切流窗口的既定代价，提前公告即可；不要试图为此放宽 Rust 的校验。

OAuth **客户端**凭据（前端 `VITE_API_AUTH_*`）倒是共用 `oauth_client_details` 表，Rust 只认 `{noop}` 与 `{bcrypt}` 前缀，切流前用上游 `deploy/README.md` 第五节的自查 SQL 看一眼前缀。

### 4.3 WebSocket 握手鉴权

Java 网关匿名可连 `/ws`；Rust 默认要求 `?token=` 或 `Authorization: Bearer`，且路径 `userId` 必须与 token 主体一致。管理端（`map_register_v3`）需要在连接 query 里带 token（上游 `docs/*/designs/ws-frontend-contract.md` 2026-11-29 节）。过渡期可以 `RUST_WS_AUTH_REQUIRED=false` 恢复 Java 语义，但仅限可信内网 / 迁移窗口，不建议带到生产常态。

### 4.4 有意不提供的域

`/api/route`、`/api/punctuate`、`/api/punctuate_audit`（打点审批流已弃用）与 `/v3/api-docs`。前端的 `openapi2ts` 仍从 Java 的 `/v3/api-docs` 生成客户端——Rust 没有 OpenAPI 产物，契约变更存在生成物漂移风险（上游 PLAN.md 前瞻事项）。切流前确认前端没有在用这三个域的接口。

### 4.5 评分统计的时区口径 —— 切流后一次性清理

上游 `deploy/README.md` 第六节记录了这个坑：`score_stat` 的日界两端不同——Java 取 JVM 默认时区（容器未设 `TZ` 即 UTC），Rust 固定按 +08:00。共用同一个库时库里会残留 Java 写的 `score_stat` 日桶行，Rust 再生成时清不掉，宽区间查询会重复计数。切流后按上游给的 SQL 盘点并一次性软删（实测一次切换有 12175 行、跨 983 个日期，**不要逐日调 `/api/score/generate`**）：

```sql
UPDATE score_stat SET del_flag = true, update_time = now()
WHERE scope = 'PUNCTUATE' AND span = 'DAY' AND del_flag = false
  AND extract(hour FROM span_start_time) <> 16;
```

重写按需发生在下一次对应区间的 `generate`。

### 4.6 其它行为差异（已知且有意）

- access token 15 天、refresh 轮换吊销旧 token、IP/UA 访问策略、JWKS 端点、被引用图标禁删、不复刻 Java 的若干 500 崩溃——这些是 Rust 的加固，需要在前端侧登记豁免而不是改回去。
- 前端对齐测试要对当前构建跑：2026-11-13 的 130 场景比对报告取证自旧部署，重新部署后应重跑（上游 PLAN.md）。

## 5. 迁移步骤

原则：**Java 栈全程保留，切流只改反代上游，回退改回来即可**。两套后端共用同一个库，schema 层面 Rust 对存量库近似 no-op（§2.1）。

### 阶段 0 · 准备（线上资源到位后）

1. 目标机器：Linux + Docker + Compose v2（本仓库不需要 cargo-make 也能用 `scripts/deploy-rust.sh`）；clone 本仓库，`cp .env.example .env`，补齐 `RUST_JWT_SECRET`（`openssl rand -base64 48`）、`MINIO_PUBLIC_BASE_URL`、`DSP_*` 等。
2. `pg_dump` 线上库并记录关键表行数基线。
3. `cargo make app-rust-migrate-status` 只读确认待执行项与 §2.1 预期一致。
4. 决定 §4.1 的 DSP 寿命问题；确认前端 WS 已带 token（§4.3）；确认 OAuth 客户端行前缀（§4.2）。

### 阶段 1 · 并行预演

```
cargo make app-rust                 # 拉镜像、起容器（自动带起 dataenv 与 img 栈）
cargo make app-rust-logs
curl -s http://127.0.0.1:11082/.well-known/jwks.json
```

Java 栈继续在 `11080` 服务，Rust 在 `11082` 独立跑。用测试账号走一遍登录 → 列表 → 写路径 → 图片上传 → WS 推送，并重跑前端对齐套件。观察日志里 `MinIO is ready`、Redis 连接、访问策略判定是否符合预期。

### 阶段 2 · 切流

把 nginx（或 whatever 反代）指向 API 的 upstream 从 Java 网关（`127.0.0.1:11080`）改到 Rust（`127.0.0.1:11082`），`reload`。同一刻：

- 全员重新登录（§4.2）；
- Rust 侧开 `RUST_TRUST_PROXY_HEADERS=true`（否则访问策略拿到的是反代地址）；
- 盯 `cargo make app-rust-logs` 与反代错误日志，重点看 401 / 403 比例、DSP Cookie 是否随登录下发、`/dsp/verify` 是否有 200。

### 阶段 3 · 回退

反代 upstream 改回 `11080` 并 `reload`，Java 栈一直活着，库也是同一个，用户重新登录一次即可。schema 方面 Rust 留下的只有状态表与两个索引，对 Java 无影响；`bz2doc` 空桶同理。

### 阶段 4 · 收尾

观察稳定后 `cargo make app-java-down` 停掉 Java 栈（`dataenv` 与 `img` 栈继续给 Rust 用）；`SOURCE_REPO / SOURCE_REF`、Nacos 端口、JKS 等配置按需清理。

## 6. 自动化部署触发

目标：镜像发布后**自动**把指定版本拉到目标机器并重建 `gsapi-api-rust`，且目标机器只做 pull / up，不编译。

```
genshin-cloud-rust master 合并 / 打 tag
        │  .github/workflows/docker.yml（Build image → GHCR latest + sha-xxxx / X.Y.Z）
        ▼
.github/workflows/deploy.yml（workflow_call / workflow_dispatch / repository_dispatch）
        │  SSH（GitHub Environment `production` 的 secrets）
        ▼
目标机器：cd genshin-cloud-env && git pull --ff-only
          scripts/deploy-rust.sh sha-xxxx   # pull → 比对 digest → up -d --no-deps → 等健康
```

- **触发开关**：上游仓库变量 `DEPLOY_AUTO=true` 时 master 推送自动串联 deploy；否则只发镜像。手动触发 / 回滚：`gh workflow run deploy.yml -f image_tag=sha-xxxxx`（任何已发布的 tag）。
- **需要的 secrets**（放在 GitHub Environment `production`）：`DEPLOY_HOST`、`DEPLOY_USER`、`DEPLOY_PORT`（可选）、`DEPLOY_SSH_KEY`（私钥）、`DEPLOY_SSH_KNOWN_HOSTS`（可选，缺省 accept-new）、`DEPLOY_ENV_DIR`（本仓库在目标机器上的路径）。资源到位后填入即可，工作流在缺 `DEPLOY_HOST` 时直接报错退出。
- **`scripts/deploy-rust.sh` 的行为**：校验数据容器在跑 → 可选 `RUST_DEPLOY_BACKUP_DIR` 触发 `pg_dump` → `compose pull` → 镜像 digest 未变且健康则跳过 → `up -d --no-deps --force-recreate api-rust` → 等健康检查（默认 120 秒），失败打印最近 50 行日志并以非零退出。
- **迁移不自动跑**：schema 变更走显式的 `cargo make app-rust-migrate`（先 `pg_dump`），避免「发版即改库」。
- **fork 上不部署**：deploy 工作流与镜像发布一样只在官方仓库生效（或显式 `DEPLOY_ALLOW_FORK=true`）。

## 7. 等线上资源确定后要做的事

| 事项 | 说明 |
| --- | --- |
| 机器规格 | Rust 单进程建议 1–2 vCPU / 512 MB–1 GB；Redis 与 Java 栈共用现有实例即可 |
| 镜像可见性 | GHCR 包若为私有，目标机器需 `docker login ghcr.io`（只读 PAT） |
| 反代 | nginx 把 `/api/*`、`/oauth/*`、`/ws`、`/dsp/*`、`/.well-known/*` 转到 `127.0.0.1:11082`，带 WebSocket 升级头；`RUST_TRUST_PROXY_HEADERS=true` |
| 域名 / 证书 | 沿用 Java 网关现有域名，切流只换 upstream |
| GitHub Environment | 建 `production` 环境，配置 §6 的 secrets 与分支保护 |
| 预演账号 | 申请一组只读 / 测试角色账号跑对齐套件 |

## 8. 本地验证记录（2026-12-17，Windows + podman 5.6 machine）

- `docker compose -f services/api-rust/compose.yaml config`：include 的数据栈、YAML 锚点合并、`ops` profile 与 `api-rust-migrate` 的 entrypoint 均按预期渲染；`DSP_SIGNING_SECRET_KEY` 未设置时以空串透传。
- `cargo make app-rust-pull`：duckscript 任务正确调用 `compose pull`（本机 podman 服务到 ghcr.io 被 403 是本地网络问题，镜像本身公开可用，宿主匿名取清单为 200、tag 列表含当天 `sha-bddd1fd`）。
- 全栈冒烟（postgres:15 / redis / MinIO，MinIO 因上游镜像下架临时用本地缓存替代）：`gsapi-api-rust` **healthy**；日志 `Postgres is ready` / `Redis is ready`；MinIO service account 不存在时按设计优雅降级（`skipping MinIO`）而非崩溃；`GET /.well-known/jwks.json` → `{"keys":[]}`（HS256 模式预期）；`POST /oauth/token` 无客户端凭据 → 401（fail-closed）；容器内 `ulimit -n` = 65536。
- 首次冒烟暴露并修复：容器内绑 80 → `PermissionDenied`（非 root + podman 无 `ip_unprivileged_port_start=0`），改为 8080 后通过；上游 `deploy/docker-compose.yml` 同样的问题在 fork PR #185 一并修了。
- `cargo make app-rust-down`：只移除 `gsapi-api-rust`，数据容器与网络保留。
- `cargo make app-rust-migrate-status`：`compose run` 默认会**协调依赖容器**（本机因 override 卷不同差点重建 postgres），`docker_run` 已加 `--no-deps`；调用路径直达 entrypoint（当前 `latest` 镜像没有 `_migration` 二进制，tini 报 `No such file`——fork PR #185 合入出镜像后即可用）。
- `scripts/deploy-rust.sh`（Git Bash）：首跑 → `pg_dump` 备份 → 重建 → 等待 → `[OK] 已就绪`；二跑 → 「镜像未变化且服务健康，跳过重建」；postgres 的 StartedAt 全程未变。新增 `RUST_DEPLOY_SKIP_PULL=1`（镜像已 `docker load` 进本地时跳过拉取）。
- 目标机器若在防火墙后，Docker 守护进程需配代理才能访问 ghcr.io（本机 podman 的服务进程就因没有代理环境而 403）。
