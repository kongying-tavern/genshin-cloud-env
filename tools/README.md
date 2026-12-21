# 空荧酒馆 · 部署环境工具

工具的目的是方便使用者对本 env 项目执行管理、迁移等操作，拿到即可用，不依赖项目外的额外资料或改造。

每个工具一个子目录。本文是这些工具的通用说明，涵盖脚本入口规范、目录规范、环境兼容性问题、S3 服务注意事项、容器规范、专属 tag 绑定和文档约定。

## 脚本入口规范

各工具的脚本统一遵守以下约定。

1. **无参数时打印说明。** 不带参数执行，以及传 `--help` / `-h`，都打印用法说明后退出，不执行任何操作。需要动手必须显式传子命令作为第一个参数，避免误运行。
2. **需要项目配置时复用根目录 `.env`。** 脚本依赖容器名、数据库账号或口令等配置时，从 `<项目根>/.env` 读取，并支持 `--env-file <path>` 覆盖默认路径。读取按 key 逐项提取，不 source 整个文件，避免无关变量干扰。功能本身与 `.env` 无关时不要强行读取。

## 目录规范

每个工具一个子目录，目录内按入口与非入口分层。

- **顶层只放入口脚本与 README。** 入口是使用者直接调用的脚本，一个工具可以有多个入口。同一功能的不同实现（如 `.sh` 与 `.ps1`）、不同功能各自的入口，只要属于本工具模块，都放顶层。README 按「文档约定」按需提供。
- **入口脚本名体现职责，不强制统一。** 如 `migrate.sh`、`fix.sh`，不统一叫 `main.sh`。
- **helpers/ 收非入口文件。** compose、被入口调用的子脚本、配置等都放 `helpers/`。有这类文件才建，单脚本工具不建。目录需要规整时，`helpers/` 下可再分子目录。

## 环境兼容性问题

以下是运行环境带来的兼容性问题，与具体服务无关。

### Bash / MSYS2

#### MSYS2 / Git Bash 路径转换

- Git Bash 会把以 `/` 开头的绝对路径参数（命令路径、`-C` 配置路径、`/tmp` 临时目录等）转成 Windows 路径，容器内命令因此找不到文件。用 `MSYS2_ARG_CONV_EXCL='*'` 排除所有参数的转换。
- `MSYS_NO_PATHCONV=1` 关闭路径转换，保护 `--entrypoint` 的绝对路径。
- `MSYS2_ARG_CONV_EXCL` 是全局开关，不能按参数单独选择。早期试过按模式列表筛选，不可行。
- `MSYS2_ARG_CONV_EXCL` 不能全局 `export`，否则会影响 `docker compose` 等命令。要局部加在调用处。
- 反过来，带 `MSYS2_ARG_CONV_EXCL='*'` 时 POSIX 路径不会被转换，直接传给 Windows 原生 docker 会被解析成 `E:\e\...`。这类路径要先转成 Windows 正斜杠形式。
- 用 heredoc 或内联命令写脚本时，命令内容也会被 MSYS 改写。写成文件再执行可以绕开。

#### 换行与转义

- `.env` 在 Windows 下可能带 CRLF，逐行读取后用 `tr -d '\r'`，否则值末尾带 `\r` 导致路径或凭证错误。
- `.env` 里形如 `KEY=E:\\dir\\subdir\\` 的双反斜杠是给 bash 用的。直接让 compose 读会拿到双反斜杠的错误路径。要先由 bash 解开 `\\` 到 `\`，再转成 `/`。
- 不 source 整个 `.env`，按 key 逐项 grep 提取，避免无关变量干扰。

#### 标准输出与管道

- MSYS2 下 `/dev/stdout` 不能作重定向目标，只有 `/dev/null` 可靠。需要静默底层命令又保留 verbose 时，用 fd 复制，例如 `exec 9>&1 8>&2`。
- `set -e` 下函数最后一条命令返回 1 会被判为失败。只打印日志的函数要显式 `return 0`。
- 未开 `pipefail` 时管道退出码取最后一个命令。校验场景要区分「有告警但成功」和「连不上导致空结果」，否则会把连接失败伪装成空结果、两端 diff 全空的假通过。
- 命令替换里的管道失败可用 `|| true` 兜住，避免 `set -e` 误判。

### Docker

#### 容器内访问宿主机

- 容器内访问宿主机用 `host.docker.internal`，并加 `--add-host=host.docker.internal:host-gateway`。

#### 容器与文件导出

- Docker Desktop 的 bind mount 顶层目录在容器内属主是 `0:0`，某些服务要求数据目录属主等于启动用户。先以 root `chown` 挂载点再 `su` 切换。
- `docker cp` 会拦截逃逸符号链接，报 invalid symlink 并中断。改用 `tar` 管道导出，并加 `-h` 解引用，避免 MSYS2 的 `tar` 创建时报 ENOENT。
- 一次性任务容器要常驻命令加 `docker exec`，不要直接让容器跑会因路径或权限问题退出的命令。

## S3 服务注意事项

以下是 S3 服务相关的具体问题，只在使用 S3 CLI 时出现。

### 凭证与地址

- 凭证含 `/`、`@` 等字符要按 URI 编码后再传给工具，避免被解析成路径或参数分隔符。用 `jq` 的 `@uri` 或 PowerShell 的 `EscapeDataString`。
- 不要用未经转换的 Base64 当 access key，Base64 可能含 `/`。
- 通过环境变量配置 endpoint 的 S3 CLI（如 `rc` 的 `RC_HOST_<alias>`），连接串只写 `scheme://host:port`，不要把路径拼进去，否则 endpoint 解析错位。

## 容器规范

工具需要容器时，遵守以下约定。

1. **归属 PROJECT_NAME compose 栈。** 容器定义在工具目录的 compose 文件里，顶层 `name` 与 services 下各 compose 保持一致（用 `${PROJECT_NAME:-gsapi}`），由脚本注入 `PROJECT_NAME` 与 `COMPOSE_PROJECT_NAME` 后启停，不裸跑 `docker run`。
2. **容器名带 PROJECT_NAME 前缀。** `container_name` 与 `hostname` 用 `${PROJECT_NAME}-` 前缀，与栈名同名，容器才会归入该栈、在 Docker Desktop 里省略前缀显示。前缀随部署实例的 `PROJECT_NAME` 变化，不写死。
3. **用固化容器。** 容器由 compose 定义、固定名、常驻命令（如 `sleep infinity`），脚本 `docker exec` 进去执行操作，用完按固定名清理，避免残留与随机名。
4. **一次性任务同样适用。** 迁移、校验等一次性任务不因"一次性"改用 `docker run --rm` 临时容器，仍按上述三条由 compose 定义固定名服务、脚本 `docker exec` 进去执行、用完清理。

工具能用本地 CLI 完成、不依赖容器时，不必引入容器，本规范不适用。

## 专属 tag 绑定

依赖特定版本配置的工具，绑定 main 分支上一个专属 git tag，只保证在该 tag 对应的 commit 上执行正常，其他 commit 不保证。

- tag 名用 `<类别>/<功能>` 形式，例如 `db/` 表示数据库类、`s3/` 表示对象存储类。
- 功能名通常与工具目录名相同，但命名依据是功能，不是工具目录。
- 这里的 tag 指 git tag，与镜像 tag 无关。部署机不必装 git，拿到该 tag 对应的配置内容即可。
- tag 管仓库代码与 compose 配置，数据目录（`DATA_DIR`）下的持久化数据不在仓库里，由脚本推进。
- 每个工具在自己的 README 写明所绑定的具体 tag 名与适用范围。

## 文档约定

### 单独 README 按信息量决定

- 单脚本工具不写独立 README，说明放在脚本头部注释与 `--help`，避免两处内容重复、改一处要同步两处。
- 多脚本协作、多阶段流程或回退验证等，信息量超出脚本承载时才写独立 README。
- README 只写 `--help` 覆盖不了的决策背景与流程，不复制用法清单。

### README 内容

- 按脚本实际情况写，不照抄参考项目或上游文档的说法。
- 绑定 tag、适用范围等背景信息在合适位置一句带过，不单独成节。
