# 空荧酒馆 · 部署环境

负责原神地图 API 各服务的容器编排、配置与启停。

## 前置条件

- Docker 与 Docker Compose
- [cargo-make](https://github.com/sagiegurari/cargo-make)（提供 `cargo make` 命令）
- Bash（tools 下脚本的运行环境，Linux / macOS 用系统自带，Windows 用 Git Bash 或 MSYS2）

## 配置

首次使用复制环境变量模板：

```
cp .env.example .env
```

编辑 `.env` 填入实际值。`.env` 含密钥，已被 git 忽略，不会提交。各配置项含义见 `.env.example` 内的注释。

### OAuth2 JWT 密钥库

API 以只读方式挂载 `${DATA_DIR}/api/secrets/oauth2.jks`，仓库与镜像内都不含密钥库。
先在 `.env` 填好 `OAUTH2_JKS_PASSWORD`，首次部署执行：

```
tools/oauth2-generate-jks/oauth2-jks.sh generate
```

Windows 下用 `tools/oauth2-generate-jks/oauth2-jks.ps1 generate`。
脚本从 `.env` 读口令与 `DATA_DIR`，默认输出到 `${DATA_DIR}/api/secrets/oauth2.jks`；
口令经环境变量传给 openssl，不出现在命令行。不带参数运行可查看完整选项。
两个脚本都拒绝覆盖已存在的密钥库文件；要重建，先执行 `remove` 子命令删除旧文件，再 `generate`。`OAUTH2_JKS_PASSWORD` 未设置时 Compose 会直接报错，属于预期的快速失败。

### RustFS 控制台反向代理

`RUSTFS_CONSOLE_PREFIX` 保持默认 `/rustfs/console`。RustFS 1.0.7 只按该前缀改写控制台页面路径，控制台调用的 Admin API 固定在 `/rustfs/admin/v3/`，登录换取临时凭证的 STS 请求发往根路径 `POST /`，且请求签名按原始路径计算，代理不能改写路径。

反向代理按以下规则转发到 `RUSTFS_PORT_CONSOLE` 对应的地址：

- `/rustfs/` 原样转发，目标不带尾 `/`，覆盖页面、静态资源、health 探测与 Admin API。
- 网站占用根路径时，另将 `POST /` 转发到同一地址供控制台登录，根路径其余请求保持归网站。

本地无需反代，直接用 `http://<主机>:${RUSTFS_PORT_CONSOLE}/rustfs/console/` 打开控制台。

## 使用

运行 `cargo make` 会显示命令列表并提示选择，各命令的说明也一并列出。带 `-build` / `-up` / `-down` 后缀的任务可单独执行构建、启动或中止阶段。

### Rust 后端（api-rust）

`services/api-rust` 以 GHCR 预构建镜像运行 Rust 后端（[`kongying-tavern/genshin-cloud-rust`](https://github.com/kongying-tavern/genshin-cloud-rust)），与 Java 栈共用 `dataenv` 的 PostgreSQL（令牌会话也在这里）与 `img` 栈的 RustFS，不需要 Nacos、网关与 Redis；镜像需 ≥ v0.7.0。对象存储凭据与公网地址直接复用 `RUSTFS_SVC_KEY` / `RUSTFS_SVC_SECRET` / `RUSTFS_PUBLIC_URL_BASE`。镜像只拉取不构建，目标机器上不做编译。

```
cargo make app-rust                 # 拉取 RUST_IMAGE_TAG 并启动（自动带起 dataenv 与 img 栈）
cargo make app-rust-logs            # 跟踪日志
cargo make app-rust-migrate-status  # 只读查看待执行的 schema 迁移
cargo make app-rust-migrate         # 应用迁移（与 Java 共用线上库前先 pg_dump）
cargo make app-rust-down            # 只停 Rust 容器，不动数据环境与 Java 栈
```

`RUST_JWT_SECRET` 与 `RUSTFS_PUBLIC_URL_BASE` 未设置时 Compose 直接报错，属于预期的快速失败。与 Java 侧的配置映射、功能缺口与切流步骤见 [docs/rust-migration.md](docs/rust-migration.md)。非交互部署入口：`tools/deploy-rust/deploy-rust.sh deploy <tag>`。

## 目录结构

```
.
├── .env.example        # 环境变量模板
├── Makefile.toml       # cargo-make 任务定义
├── assets/             # 静态资源
├── docs/               # 部署说明（Java → Rust 迁移）
├── helpers/            # cargo-make 工具脚本
├── tools/              # 独立工具
│   ├── README.md       #   通用说明与脚本入口规范
│   ├── pg-upgrade-15-19/  #  PG15→19 数据库升级
│   ├── pg-fix-collation-version/ # 排序规则版本漂移修复
│   ├── oauth2-generate-jks/ # OAuth2 JWT 密钥库生成
│   └── deploy-rust/    #   Rust 后端非交互部署
├── .cache/             # 构建期临时产物（不入库）
│   ├── source/         #   API 源码拉取目录
│   └── api-config/     #   API 配置模板渲染产物
└── services/           # 各服务独立编排，可单独使用
    ├── _common/        #   通用资源
    │   └── config/     #     通用构建配置
    ├── _network/       #   通用网络定义
    ├── dataenv/        #   数据环境
    ├── api/            #   API 服务（Java）
    │   ├── compose/    #     Docker Compose 相关
    │   └── templates/  #     配置模板
    ├── api-rust/       #   API 服务（Rust，GHCR 镜像）
    ├── rustfs/         #   RustFS 对象存储
    │   ├── config/     #     配置
    │   ├── scripts/    #     脚本
    │   └── tests/      #     相关测试
    ├── rustfs-img2webp/#   RustFS 图片转 WebP 服务
    │   ├── compose/    #     Docker Compose 相关
    │   └── src/        #     代码
    └── rustfs-proxy/   #   RustFS 图片代理服务
        ├── compose/    #     Docker Compose 相关
        ├── config/     #     配置
        └── tests/      #     相关测试
```
