# Java → Rust 后端迁移研究

> 本文回答三个问题：Rust 后端怎么接进本仓库的容器栈、与 Java 侧有哪些配置和功能上的差异、以及上线怎么自动化。线上资源分配尚未确定，先把不依赖资源的部分做完并验证。

## 0. 结论速览

- **拓扑上复用现有栈**：Rust 后端是单进程（容器内监听 8080），同时挂 `gsapi-api`（PostgreSQL）与 `gsapi-img`（RustFS）两个网络，不需要 Nacos、网关与 Redis——鉴权、访问策略、限流、Socket.IO 推送都在进程内，令牌会话落在 PostgreSQL。本仓库新增 `services/api-rust` 编排与 `cargo make app-rust*` 任务。
- **对象存储对齐 RustFS 布局**（tag `s3/rustfs-migrate-minio-cleanup`）：凭据复用 `rustfs-init` 创建的上传服务账号，公网地址复用 `RUSTFS_PUBLIC_URL_BASE`（`rustfs-proxy`）。编排 include 了 `rustfs` 栈并等待 `rustfs-init` 完成——后端启动期就要检查桶，存储未就绪会降级为「未配置对象存储」且直到重启前上传都失败。
- **令牌会话落在 PostgreSQL，不需要 Redis**：access / refresh token 的服务端状态（每个 `jti` 一条，每次鉴权都要求它存在，缺失即视为已吊销）由镜像 ≥ v0.8.0 的 `SESSION_STORE=pg` 存进业务库（Kirino 的会话 / 单次凭证存储，表由镜像迁移建好），重启与发版不丢会话，多副本一致。限流与档案缓存用进程内实现。新布局里本就没有 Redis（MinIO 栈删除后 `rustfs-img2webp` 改用磁盘队列），编排不再引入它。
- **镜像只拉取、不构建**：镜像由 `kongying-tavern/genshin-cloud-rust` 的 CI 推到 GHCR，目标机器只做 `docker pull` + `compose up`（远程机器禁止编译，见该仓库 AGENTS.md 2026-12-17 规则）。
- **共用同一个库是低风险的**：Rust 的迁移链对 Java 建出的库基本是 no-op（见 §2.1），两套后端可以并行跑在同一个 PostgreSQL 上做预演。
- **最大的功能缺口是 DSP**：Java `dev-single` 已上线的 **DSP 数据防护** 在 Rust 官方 master 尚未合入（fork PR langyo/genshin-cloud-rust#186 待合）；票据寿命与 access token 的节律问题维护者已有结论（§4.1），Rust 侧已按结论把 access token 收回 30 分钟节律（fork PR langyo/genshin-cloud-rust#191，待合）。
- **上线模型**：先并行预演、再用反代切流、Java 栈保留随时回退（§5）；自动化触发链路为 GHCR 镜像推送 → GitHub Actions 经 SSH 调用本仓库 `tools/deploy-rust/deploy-rust.sh`（§6）。

## 1. 两套栈的拓扑对照

| | Java（`services/api`） | Rust（`services/api-rust`） |
| --- | --- | --- |
| 进程 | `api-builder`（Maven 构建）→ `api-gateway`（Spring Cloud Gateway）+ `api-core` | 单容器 `${PROJECT_NAME}-api-rust`（axum，tini 转发 SIGTERM） |
| 鉴权边界 | 网关校验 JWT（JWKS 来自 api-core），把 `userName / Authorities / userId` 写成请求头转给 api-core；api-core 自身 permitAll，只绑回环 | 进程内校验 JWT（`Authorization: Bearer`）；对外直接暴露 |
| 配置来源 | Nacos + 构建期渲染进镜像的 yml（`services/api/templates`） | 全部环境变量，容器启动时注入（改配置 = 重建容器） |
| 服务发现 | Nacos | 无（单进程） |
| 网络 | `gsapi-api` + `gsapi-img` | 同左 |
| 对外端口 | `GATEWAY_PORT=11080`（网关），`API_PORT=11081` 仅回环 | `RUST_PORT=11082` → 容器 **8080**（非特权端口；镜像以 uid 10001 运行，绑 80 依赖 Docker 默认的 `ip_unprivileged_port_start=0`，podman / rootless 下会 EACCES） |
| 健康检查 | 无（靠 Nacos 就绪） | `GET /.well-known/jwks.json`（纯计算探针，不依赖 DB） |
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

结论：对线上库跑 `up` 的净效果 ≈ 一张状态表 + 两个索引。仍然遵守纪律：**先 `pg_dump` 并记录基线行数，先用 `cargo make app-rust-migrate-status` 只读看一眼**，再执行 `app-rust-migrate`。迁移任务用的是镜像内的 `_migration` 二进制——官方 master 的 Dockerfile 目前只打包 `_router`，需等 fork PR langyo/genshin-cloud-rust#185（迁移二进制 + 部署触发）合入出镜像后才能用。

### 2.2 令牌会话（dataenv 栈的 PostgreSQL，`SESSION_STORE=pg`）

Rust 把 access / refresh token 的服务端状态放在 PostgreSQL：**每次鉴权都要求该 `jti` 的会话行存在，行明确不存在即判定为已吊销**，登出 / 踢出 / 改密 / 刷新轮换都靠删行（或推进 subject 的版本锚点）生效。实现是 Kirino 的 `PersistentSessionStore` / `DbConsumableStore`（走 sea-orm 的同一个 sqlx 连接池）：access 会话是 `rbac_sessions` 的一行，refresh 会话是 `oauth_refresh_tokens` 里的单次凭证（原子认领 = 一条 `DELETE … RETURNING`），`kirino_subject_versions` 是撤销全部的版本锚点。三张表由镜像内的迁移建在业务 schema；镜像启动期的 `ensure_schema` 只是幂等预热。

- 编排固定 `SESSION_STORE=pg`（`RUST_SESSION_STORE` 可改）：PG 本就是必需组件，会话存储不可达即 fail-closed，没有「降级为不查会话」的模式。
- **不需要 Redis，也不需要额外持久化配置**：会话随业务库一起备份 / 恢复，重启与发版不丢会话，多副本天然一致。
- 限流（`rl:` / `login_fail:`）与 BinaryMD5 档案缓存只有进程内实现（按实例计数），单实例部署与 Java 时代行为一致。

### 2.3 RustFS（rustfs 栈，`rustfs:9000`）

- 凭据：复用 `rustfs-init` 创建的上传服务账号（`RUSTFS_SVC_KEY / RUSTFS_SVC_SECRET`，策略 `services/rustfs/config/policy/uploadService.json`）。镜像里的对象存储变量沿用 `MINIO_*` 命名（通用 S3 客户端，MinIO / RustFS 同一套代码）。
- 桶：`images` 由 `rustfs-init` 建好并设匿名下载策略、开版本控制。Rust 后端启动期对已存在的桶只读策略——已授予全桶匿名 `s3:GetObject` 就原样保留，缺少策略才补挂、不覆盖 `rustfs-init` 的结果（需镜像 ≥ v0.6.7）。此外 Rust 还会创建 `bz2doc` 桶（代码里没有任何地方用它，历史遗留，无害）。
- **`RUSTFS_BUCKET_IMAGE` 必须保持 `images`**：Rust 代码把桶名硬编码为 `images`，改名后 Java 正常而 Rust 上传落到另一个桶。
- 公网地址：Rust 回写 `fileUrl` 用 `MINIO_PUBLIC_BASE_URL` + `/<bucket>/<key>`，编排直接映射 `RUSTFS_PUBLIC_URL_BASE`（`rustfs-proxy` 入口，webp 回退链照常生效）。`rustfs-proxy` 不发 CORS 头，浏览器端取图需要时开 `RUST_ICON_PROXY_BASE` 并把 `RUSTFS_PUBLIC_URL_BASE` 的 host 填进 `RUST_ICON_PROXY_HOSTS`，由 Rust 的 `/cdn/img-proxy` 转发。
- 上传契约一致（对象键 = 客户端 `filePath`，同路径复用），`rustfs-img2webp` 通过 bucket notification 触发，不需要改。

### 2.4 迁移期的两种布局

上游用两个专属 tag 标记对象存储迁移的前后状态，本仓库的 Rust 编排以迁移后的布局为准：

| tag | 布局 | 对 Rust 栈的影响 |
| --- | --- | --- |
| `s3/rustfs-migrate-minio` | MinIO 与 RustFS 两端并存，`tools/rustfs-migrate-minio` 只搬对象；桶策略、服务账号由 `rustfs-init` 从 `.env` 重建 | 迁移期按 `tools/rustfs-migrate-minio/README.md` 只起两端存储本体、不起 proxy 与 img2webp；此时不要启动 Rust 栈——`app-rust` 会连带 `img-up`（整个 RustFS 栈） |
| `s3/rustfs-migrate-minio-cleanup` | 删除 MinIO 编排与命令，图片访问改走 `rustfs-proxy` | `cargo make app-rust` 即可：编排 include `rustfs` 栈并等 `rustfs-init` 完成 |

Rust 栈从不依赖 MinIO：数据经 `migrate.sh` 复制并 `verify` 一致、`img-down` 后用 `rustfs-stack` 重建 RustFS 一侧，就可以在 cleanup 布局上起 Rust。

### 2.5 不再需要的东西

Nacos（配置中心 + 服务发现）与 Spring Cloud Gateway。网关承担的 JWT 校验、`env` 环境校验、按角色的 URL 放行（`authoritiesFilter`）在 Rust 侧由进程内的鉴权中间件与访问策略承担，语义有意对齐而不是逐字复刻（见上游 `docs/zh-Hans/guides/sync-with-java-roadmap.md`）。

## 3. 配置映射（Java → Rust）

| Java（Nacos / 模板） | Rust（环境变量） | 说明 |
| --- | --- | --- |
| `spring.datasource.*` | `DB_HOST=postgresql` `DB_PORT=5432` `DB_USERNAME/DB_PASSWORD/DB_DATABASE/DB_SCHEMA` | 同一套 `PGSQL_*` |
| —（Java 的会话在 JWT 自身） | `SESSION_STORE=pg` | 令牌会话存 PostgreSQL（§2.2），编排固定，`RUST_SESSION_STORE` 可改 |
| `image.s3.endpoint/key/secret` | `MINIO_BASE_URL=http://rustfs:9000` `MINIO_ACCESS_KEY/MINIO_SECRET_KEY` | 同一个上传服务账号 `RUSTFS_SVC_*` |
| `image.s3.public-url-base` | `MINIO_PUBLIC_BASE_URL` | 同一个 `RUSTFS_PUBLIC_URL_BASE` |
| `image.s3.bucket` | 固定 `images` | Rust 代码里硬编码；`RUSTFS_BUCKET_IMAGE` 保持 `images` |
| OAuth2 JKS（`oauth2.jks`，RSA 对 + kid） | `JWT_SECRET`（HS256）或 `JWT_RSA_PRIVATE_KEY_PEM`（RS256） | **密钥体系不同，token 不互通**（§4.2） |
| 网关 `env` 校验 / `JwtAccessToken.env` | `APP_ENV` | 登录响应 `env` 字段；生产填 `prod` |
| `dsp.*`（`application-dsp.yml`） | `DSP_*` 同名变量 | 编排已透传，等 Rust DSP 落地即生效（§4.1） |
| 网关 `passFilter` 匿名 WS | `WS_AUTH_REQUIRED`（默认 true）、`WS_SOCKETIO_PATH=/ws` | §4.3 |
| — | `TRUST_PROXY_HEADERS` | nginx 反代后必须 true，否则访问策略拿到反代地址 |
| — | `CORS_ALLOW_ORIGIN` | Java 没有 CORS 配置（同源 / 反代部署）；Rust 默认同样不发 |
| — | `ICON_PROXY_BASE` / `ICON_PROXY_HOSTS` | Rust 独有的图标代理改写，留空 = 关闭，与 Java 行为一致（§2.3） |
| — | `CDN_UPSTREAM` | Rust 自带 `/cdn/*` 反代，默认上游与前端静态站一致 |
| — | `LOG_DIR=/data/logs` → `${DATA_DIR}/api-rust/logs` | 同时写 stderr（`docker logs`） |

完整变量说明见 `.env.example` 的「Rust 后端」段与上游 README「环境变量」表。

## 4. 功能缺口与风险清单

按对切流的影响排序。

### 4.1 DSP 数据防护 —— 阻塞项

Java `dev-single` 已合入（PR #242）并在本仓库模板里预留了配置：登录 / 刷新成功时给白名单角色（`ADMIN / MAP_MANAGER / MAP_BETA`）下发两个 HMAC-SHA256 签名 Cookie（`{prefix}Payload=uid=<uid>&exp=<exp>` 与 `{prefix}Sign=<hex>`），CDN 边缘函数据此放行受保护资源，再把校验结论用回流密钥签名回调 `POST /dsp/verify` 复核。**Rust 官方 master 目前没有 DSP 代码**——切流后管理员拿不到 DSP 凭证，受保护资源会被边缘拒绝。现状：fork PR langyo/genshin-cloud-rust#186 已逐字节移植，待合入官方 master 后随镜像发布；本仓库的 `services/api-rust` 编排已把 `.env` 里的 `DSP_*` 原样透传，镜像支持后无需再改编排。`DSP_SIGNING_SECRET_KEY` 留空即关闭（`/dsp/verify` 404、不下发），非空则启动期逐项校验、任一不合法拒绝启动。

移植规格（协议逐字节对齐，Rust 侧分支 `feat/dsp`）：

- 载荷规范形态 `uid=<1..16 位>&exp=<1..12 位>`，整串匹配；uid ≤ 2^53-1，exp < 10^11（拦「秒写成毫秒」）。
- 第一段签名 `Sign = hex(HMAC-SHA256(DSP_SIGNING_SECRET_KEY, payload))`；第二段（边缘回流）待签串 `payload + "\n" + timestamp 原文`，密钥按 `kid mod 槽位数` 取 `DSP_EDGE_TOKENS` 对应项；签名常量时间比较，形态必须 64 位小写 hex。
- `/dsp/verify` 判定顺序：字段齐全 → kid 范围 → 时间窗（`DSP_EDGE_CALLBACK_WINDOW_SECONDS`）→ 第二段签名 → 载荷结构 → 过期容差（`DSP_EDGE_TICKET_TOLERANCE_SECONDS`）→ 业务判定；全部拒绝路径 403 + `Cache-Control: no-store`，成功 200 空体。
- 启用开关：`DSP_SIGNING_SECRET_KEY` 非空即启用，启动期校验全部 `DSP_*`（密钥 ≥ 32 字节、槽位互不重复且不等于签发密钥、角色 code 真实存在、RFC 4231 自检），任一不合法拒绝启动；留空 = 关闭（`/dsp/verify` 404，不下发 Cookie）。
- 签发失败只记 warn，不影响登录；签发成功写一条 `DSP_ISSUE` 操作日志（含 sign / exp / traceTag）。

**票据寿命与 access token 的节律——维护者已拍板（2026-12-24）**：DSP 的设计前提是「凭证寿命 ≥ access_token 有效期」，否则凭证先过期、token 还活着，前端收不到 401 就不会刷新，用户卡在边缘 403。Java 的 access token 为 1800 秒，本仓库 `.env` 里 `DSP_SIGNING_EXPIRY_SECONDS=1830` 即按此校准。维护者明确：**短寿命是刻意的场景设计，DSP 就是要随令牌刷新而刷新**。因此对齐方向不是把 DSP 放大到 Rust 当前的 15 天 token，而是 **Rust 后端把 access token 有效期收回 Java 的 30 分钟节律**（`EXPIRED_APPEND_DURATION`，上游 `feat/dsp` 分支 `.env.example` 里「DSP 放大到 1,296,000 秒」的说明以本结论为准）。这项改动在 genshin-cloud-rust 侧尚未完成，开 DSP 切流前必须落地；共享 `.env` 的 `DSP_SIGNING_EXPIRY_SECONDS` 对两端保持同一值即可。

### 4.2 Token 不互通 —— 切流即全员重新登录

Java 的 token 由 Spring OAuth2 用 JKS 里的 RSA 对签发，声明是 `user_name / userId / authorities / env`，有效期 1800 秒；Rust 的 token 声明是 `sub / jti / iss=genshin-cloud / aud=genshin-map / token_type`，校验时强制 iss / aud，还会查 PostgreSQL 里的会话条目。**即使把 JKS 里的 RSA 私钥导出成 PEM 给 Rust，Java 签发的存量 token 在 Rust 侧也验不过**。切流那一刻所有用户（含 refresh token）失效，需要重新登录。这是切流窗口的既定代价，提前公告即可；不要试图为此放宽 Rust 的校验。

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

- refresh 轮换吊销旧 token、IP/UA 访问策略、JWKS 端点、被引用图标禁删、不复刻 Java 的若干 500 崩溃——这些是 Rust 的加固，需要在前端侧登记豁免而不是改回去。access token 寿命按 §4.1 的结论收回 30 分钟节律，不属于保留项。
- 前端对齐测试要对当前构建跑：2026-11-13 的 130 场景比对报告取证自旧部署，重新部署后应重跑（上游 PLAN.md）。

## 5. 迁移步骤

原则：**Java 栈全程保留，切流只改反代上游，回退改回来即可**。两套后端共用同一个库，schema 层面 Rust 对存量库近似 no-op（§2.1）；对象存储按 §2.4 先完成到 RustFS 的迁移，Rust 栈跑在 cleanup 布局上。

### 阶段 0 · 准备（线上资源到位后）

1. 目标机器：Linux + Docker + Compose v2（本仓库不需要 cargo-make 也能用 `tools/deploy-rust/deploy-rust.sh`）；clone 本仓库到 `s3/rustfs-migrate-minio-cleanup` 对应的配置，`cp .env.example .env`，补齐 `RUST_JWT_SECRET`（`openssl rand -base64 48`）、`RUSTFS_*`、`DSP_*` 等。
2. 对象存储迁移完成：`tools/rustfs-migrate-minio` 的 `migrate` / `verify` 通过，`img-down` 后 `cargo make rustfs-stack` 重建 RustFS 一侧。
3. `pg_dump` 线上库并记录关键表行数基线。
4. `cargo make app-rust-migrate-status` 只读确认待执行项与 §2.1 预期一致。
5. 确认 §4.1 的 Rust token 节律已对齐；确认前端 WS 已带 token（§4.3）；确认 OAuth 客户端行前缀（§4.2）。

### 阶段 1 · 并行预演

```
cargo make app-rust                 # 拉镜像、起容器（自动带起 dataenv 与 img 栈）
cargo make app-rust-logs
curl -s http://127.0.0.1:11082/.well-known/jwks.json
```

Java 栈继续在 `11080` 服务，Rust 在 `11082` 独立跑。用测试账号走一遍登录 → 列表 → 写路径 → 图片上传 → WS 推送，并重跑前端对齐套件。观察日志里 `Postgres is ready` / `Session store is ready (pg)` / `MinIO is ready`（第三条是 Rust 对 S3 兼容存储的统一日志文案，指向 RustFS）、访问策略判定是否符合预期；启动日志里不应出现 `policy does not grant anonymous object reads`——出现即说明 `rustfs-init` 的匿名策略与后端判定不一致，需排查而不是等它自愈。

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

目标：镜像发布后**自动**把指定版本拉到目标机器并重建 `${PROJECT_NAME}-api-rust`，且目标机器只做 pull / up，不编译。

```
genshin-cloud-rust master 合并 / 打 tag
        │  .github/workflows/docker.yml（Build image → GHCR latest + sha-xxxx / X.Y.Z）
        ▼
.github/workflows/deploy.yml（workflow_call / workflow_dispatch / repository_dispatch）
        │  SSH（GitHub Environment `production` 的 secrets）
        ▼
目标机器：cd genshin-cloud-env && git pull --ff-only
          tools/deploy-rust/deploy-rust.sh deploy sha-xxxx   # pull → 比对 digest → up -d --no-deps → 等健康
```

- **触发开关**：上游仓库变量 `DEPLOY_AUTO=true` 时 master 推送自动串联 deploy；否则只发镜像。手动触发 / 回滚：`gh workflow run deploy.yml -f image_tag=sha-xxxxx`（任何已发布的 tag）。部署工作流本身在上游 fork PR langyo/genshin-cloud-rust#185 里，尚未合入。
- **需要的 secrets**（放在 GitHub Environment `production`）：`DEPLOY_HOST`、`DEPLOY_USER`、`DEPLOY_PORT`（可选）、`DEPLOY_SSH_KEY`（私钥）、`DEPLOY_SSH_KNOWN_HOSTS`（可选，缺省 accept-new）、`DEPLOY_ENV_DIR`（本仓库在目标机器上的路径）。资源到位后填入即可，工作流在缺 `DEPLOY_HOST` 时直接报错退出。
- **`deploy-rust.sh` 的行为**：无参数或 `--help` 只打印用法；`deploy [tag]` 先校验 `${PROJECT_NAME}-postgres` / `-rustfs` 在运行 → 可选 `RUST_DEPLOY_BACKUP_DIR` 触发 `pg_dump` → `compose pull` → 镜像 digest 未变且健康则跳过 → `up -d --no-deps --force-recreate api-rust` → 等健康检查（默认 120 秒），失败打印最近 50 行日志并以非零退出。配置文件用 `--env-file` 指定，缺省 `.env`。
- **迁移不自动跑**：schema 变更走显式的 `cargo make app-rust-migrate`（先 `pg_dump`），避免「发版即改库」。
- **fork 上不部署**：deploy 工作流与镜像发布一样只在官方仓库生效（或显式 `DEPLOY_ALLOW_FORK=true`）。

## 7. 等线上资源确定后要做的事

| 事项 | 说明 |
| --- | --- |
| 机器规格 | Rust 单进程建议 1–2 vCPU / 512 MB–1 GB；令牌会话行在 PostgreSQL 里，每个在线 token 两行、按 token 有效期过期，无需单独估算内存 |
| 镜像可见性 | GHCR 包若为私有，目标机器需 `docker login ghcr.io`（只读 PAT） |
| 反代 | nginx 把 `/api/*`、`/oauth/*`、`/ws`、`/dsp/*`、`/.well-known/*` 转到 `127.0.0.1:11082`，带 WebSocket 升级头；`RUST_TRUST_PROXY_HEADERS=true` |
| 域名 / 证书 | 沿用 Java 网关现有域名，切流只换 upstream |
| GitHub Environment | 建 `production` 环境，配置 §6 的 secrets 与分支保护 |
| 预演账号 | 申请一组只读 / 测试角色账号跑对齐套件 |

## 8. 本地验证

在 cleanup 布局（`s3/rustfs-migrate-minio-cleanup`）上对齐后，Windows + Compose v2.39 / cargo-make 0.37：

- `docker compose -f services/api-rust/compose.yaml config`：include 的 dataenv / rustfs 栈、YAML 锚点合并、`ops` profile 与 `api-rust-migrate` 的 entrypoint 均按预期渲染；`RUSTFS_PUBLIC_URL_BASE` / `RUST_JWT_SECRET` 缺失时按预期报错；`DSP_SIGNING_SECRET_KEY` 未设置时以空串透传。
- `cargo make --list-all-steps` 列出 `app-rust*` 全部任务；`assets/commands.json` 可被面板解析。
- `tools/deploy-rust/deploy-rust.sh`：无参与 `--help` 只打印用法（退出 0）、不执行任何操作；未知子命令退出 1；缺 `.env` 退出 1。
- 全栈冒烟沿用旧布局的结论：容器内绑 80 在非 root + podman 下 `PermissionDenied`，改 8080 后通过；`ulimit -n` = 65536；`compose run` 对迁移任务需 `--no-deps`（`docker_run` 已带），否则会因 override 卷差异协调依赖容器、差点重建 postgres。目标机器若在防火墙后，Docker 守护进程需配代理才能访问 ghcr.io。
