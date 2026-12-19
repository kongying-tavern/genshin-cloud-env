# 团队 Gitea（git.minemc.top:23001）对接研究

> 2026-12-17 匿名探测所得；涉及凭据的操作尚未执行（见 §5）。

## 1. 它是什么

| 项 | 实测 |
| --- | --- |
| 服务 | Gitea **1.20.0-rc2**（`/api/v1/version`），主页 `http://git.minemc.top:23001/` |
| 位置 | 与开发服务器 `ddns.minemc.top` 同域（Rust 的图标图床、Java 的 `genshin_map` 库都在那台机器上） |
| 容器镜像仓库 | **已启用**：`GET /v2/` 返回 Docker Registry v2 协议的 `401 {"errors":[{"code":"UNAUTHORIZED"}]}` |
| 匿名可见范围 | 仅组织 `kongying-tavern-pub` 的 `docs-images`；`genshin-cloud-env` / `genshin-cloud-rust` / `genshin-map-cloud` 匿名均 404（私有或未建）；用户 `lAn` 存在但无公开仓库；`kongying-tavern` 组织不可见 |
| 包 API | `/api/v1/packages/<owner>` → `401 token is required` |
| Gitea Actions | runner 注册 API `/api/v1/admin/runners/registration-token` → 404；1.20.0-rc2 的 Actions 仍是 alpha，**不建议**现在把部署流水线放上去 |

## 2. 为什么要对接：现状的痛点

- Rust 镜像现在只在 GHCR（`ghcr.io/kongying-tavern/genshin-cloud-rust`，公开包，发布正常）。但国内机器直连 ghcr.io 很不稳定——本机 podman 的服务进程就被 403，只有带代理的 shell 能拉。目标机器若在防火墙后，要么给 Docker 守护进程配代理，要么把镜像同步到一个内网可达的 registry。
- 这个 Gitea 的容器仓库正好是内网可达的那一个。

## 3. 推荐方案：镜像同步到 Gitea 容器仓库

```
GitHub Actions（genshin-cloud-rust 的 docker.yml）
  ├─ 推 GHCR（现状）
  └─ 配置了 GITEA_REGISTRY_* secrets 时：docker buildx imagetools create 把同一组 tag 复制到
       git.minemc.top:23001/<owner>/genshin-cloud-rust
                         │
目标机器：RUST_IMAGE=git.minemc.top:23001/<owner>/genshin-cloud-rust
          cargo make app-rust / scripts/deploy-rust.sh 照常（只换镜像名）
```

`imagetools create` 直接在 registry 之间复制 manifest 与 blob，不把镜像拉到 runner 本地再推。本仓库侧已就位：`RUST_IMAGE`（镜像名，不含 tag）可整体替换，缺省仍是 GHCR。

### 需要的凭据与配置

| 项 | 说明 |
| --- | --- |
| Gitea 访问令牌 | 个人设置 → 应用 → 生成令牌，权限只需 **包读写**（`package:read` + `package:write`）；用专用账号或最小权限，不要用管理员令牌 |
| 镜像命名空间 | `git.minemc.top:23001/<owner>/genshin-cloud-rust`，`<owner>` 是 Gitea 上的用户或组织名（**全小写**，registry 对大小写敏感） |
| GitHub secrets（官方仓库或 Environment） | `GITEA_REGISTRY`（如 `git.minemc.top:23001`）、`GITEA_REGISTRY_USER`、`GITEA_REGISTRY_TOKEN`；可选 `GITEA_REGISTRY_INSECURE=true` |
| 目标机器 | 该 registry 是 **明文 HTTP**：`/etc/docker/daemon.json` 加 `"insecure-registries": ["git.minemc.top:23001"]` 后重启 dockerd；或给 registry 前置 TLS |
| 目标机器登录 | 镜像包若为私有需 `docker login git.minemc.top:23001`（同一令牌）；`~/.docker/config.json` 只是 base64 不是加密，用专用账号并 600 |

## 4. 其它可选方向

- **仓库镜像到 Gitea**：把 `genshin-cloud-env` / `genshin-cloud-rust` 做成 Gitea 的 pull mirror（Gitea 定时从 GitHub 拉），部署服务器 `git pull` 走内网。需要在 Gitea 建仓库的权限；`deploy-rust.sh` 的 `ENV_DIR` 改指内网 clone 即可，其它不变。
- **Gitea Actions**：等实例升级到 Actions 正式版（≥ 1.21）且有 runner 后再评估；现在 1.20.0-rc2 没有 runner 注册 API。

## 5. 凭据纪律

- 任何令牌 / 密码**不进任何 git 文件**（含 `.env.example`、注释、文档），本仓库 `.env` 已被 gitignore。
- 令牌只放 GitHub secrets（CI 用）与目标机器的 `docker login`（部署用）；需要在本机操作时用 git 凭据管理器交互存入，不落盘到脚本或临时文件。
- 泄漏处置：立即在 Gitea 吊销并重发令牌（令牌的权限范围要最小化，缩小影响面）。

## 6. 待你确认

1. 镜像命名空间用哪个 owner（组织 `kongying-tavern` 还是个人 `lAn`）？
2. registry 继续走明文 HTTP（目标机器登记 insecure-registries），还是会在前面加 TLS？
3. 是否同时要做仓库镜像（§4）？
