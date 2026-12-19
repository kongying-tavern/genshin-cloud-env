# 空荧酒馆 · 部署环境

负责原神地图 API 各服务的容器编排、配置与启停。

## 前置条件

- Docker 与 Docker Compose
- [cargo-make](https://github.com/sagiegurari/cargo-make)（提供 `cargo make` 命令）
- JDK（提供 `keytool`，用于生成 OAuth2 JWT 密钥库）

## 配置

首次使用复制环境变量模板：

```
cp .env.example .env
```

编辑 `.env` 填入实际值。`.env` 含密钥，已被 git 忽略，不会提交。各配置项含义见 `.env.example` 内的注释。

### OAuth2 JWT 密钥库

API 以只读方式挂载 `${DATA_DIR}/api/secrets/oauth2.jks`，仓库与镜像内都不含密钥库。把下面命令里的
`<DATA_DIR>` 换成 `.env` 中 `DATA_DIR` 的实际值，首次部署生成：

```
scripts/generate-oauth2-jks.sh -p <口令> -o "<DATA_DIR>/api/secrets/oauth2.jks"
```

Windows 下用 `scripts/generate-oauth2-jks.ps1 -Password <口令> -Output "<DATA_DIR>\api\secrets\oauth2.jks"`。
不带参数运行脚本可查看完整选项。两个脚本都拒绝覆盖已存在的密钥库文件。

生成后把同一口令写入 `.env` 的 `OAUTH2_JKS_PASSWORD`。该变量未设置时 Compose 会直接报错，属于预期的快速失败。

## 使用

运行 `cargo make` 会显示命令列表并提示选择，各命令的说明也一并列出。带 `-build` / `-up` / `-down` 后缀的任务可单独执行构建、启动或中止阶段。

## Rust 后端（api-rust）

`services/api-rust` 以 GHCR 预构建镜像运行 Rust 后端（[`kongying-tavern/genshin-cloud-rust`](https://github.com/kongying-tavern/genshin-cloud-rust)），与 Java 栈共用 `dataenv` 的 PostgreSQL 和 `img-minio` 的 Redis / MinIO，不需要 Nacos 与网关。镜像只拉取不构建，目标机器上不做编译。

```
cargo make app-rust                 # 拉取 RUST_IMAGE_TAG 并启动（自动带起 dataenv 与 img 栈）
cargo make app-rust-logs            # 跟踪日志
cargo make app-rust-migrate-status  # 只读查看待执行的 schema 迁移
cargo make app-rust-migrate         # 应用迁移（与 Java 共用线上库前先 pg_dump）
cargo make app-rust-down            # 只停 Rust 容器，不动数据环境与 Java 栈
```

`RUST_JWT_SECRET` 与 `MINIO_PUBLIC_BASE_URL` 未设置时 Compose 直接报错，属于预期的快速失败。与 Java 侧的配置映射、功能缺口与切流步骤见 [docs/rust-migration.md](docs/rust-migration.md)。供 CI 经 SSH 调用的非交互入口：`scripts/deploy-rust.sh <tag>`。

## 目录结构

```
.
├── .env.example        # 环境变量模板
├── Makefile.toml       # cargo-make 任务定义
├── assets/             # 静态资源
├── docs/               # 部署说明（Java → Rust 迁移等）
├── helpers/            # cargo-make 工具脚本
├── scripts/            # 辅助生成 / 部署脚本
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
    ├── img-minio/      #   图片 MinIO 存储栈
    │   ├── compose/    #     Docker Compose 相关
    │   ├── config/     #     配置
    │   ├── scripts/    #     脚本
    │   ├── src/        #     代码
    │   └── tests/      #     相关测试
    └── img-minio-proxy/ #   图片 MinIO 代理服务
        ├── compose/    #     Docker Compose 相关
        ├── config/     #     配置
        └── tests/      #     相关测试
```
