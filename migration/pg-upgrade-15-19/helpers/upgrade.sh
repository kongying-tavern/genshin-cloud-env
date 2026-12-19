#!/usr/bin/env bash
# ============================================================
# PostgreSQL 15 -> 19 升级驱动（--check / --run；由 migrate.sh 调用）
#
# 职责：
#   1. 读项目根 .env，解开 DATA_DIR 的 \\ 转义并转成 compose 可用的正斜杠路径
#   2. 从 postgres:15 官方镜像导出 PG15 完整安装目录（bin/lib/share）到 .cache
#   3. 调 docker compose 启动 pg-upgrade 容器
#
# 为什么要有这层转换：
#   - .env 里 DATA_DIR=E:\\Storage\\GsApi\\ 的 \\ 是给 bash 用的；
#   - 直接让 compose 读 .env，插值会拿到双反斜杠（错误路径）；
#   - 必须先由 bash 解开 \\ -> \，再转成 /，compose 插值才正确。
#
# 用法:
#   bash migration/pg-upgrade-15-19/helpers/upgrade.sh --check     # 只读预检（默认，安全）
#   bash migration/pg-upgrade-15-19/helpers/upgrade.sh --run       # 正式升级（--copy 复制数据，需先备份）
#   bash migration/pg-upgrade-15-19/helpers/upgrade.sh --dry-run   # 只打印解析结果与 compose 配置，不执行
#   bash migration/pg-upgrade-15-19/helpers/upgrade.sh --help
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
ENV_FILE="${ENV_FILE:-$PROJECT_ROOT/.env}"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yaml"

usage() {
    cat <<'EOF'
PostgreSQL 15 -> 19 升级驱动（--check / --run）

用法:
  bash migration/pg-upgrade-15-19/helpers/upgrade.sh [--check|--run|--dry-run] [--env-file <path>]
  bash migration/pg-upgrade-15-19/helpers/upgrade.sh --help

模式（互斥，默认 --check）:
  --check     pg_upgrade --check 只读预检，不迁移数据。安全，可反复跑。
  --run       正式升级（--copy 复制数据文件，需双份磁盘）。数据回退靠 postgresql15-backup 恢复，
             配置回退靠部署升级前的版本，见 README。
  --dry-run   只打印路径解析结果和 docker compose config，不导出工具链、不启动容器。

选项:
  --env-file <path>  指定 .env（默认 <项目根>/.env）

前置:
  - 已停掉所有写库应用与正式容器，旧目录 postgresql15 干净关闭（无 postmaster.pid）
  - 旧目录 ${DATA_DIR}/postgresql15 是 PG15 数据
  - 新目录 ${DATA_DIR}/postgresql 为空或不存在
  - 本机有官方镜像 postgres:15 / postgres:19（PG15 仅用于导出工具链与预检）

注意:
  - compose 里的路径由本脚本注入，不要绕过本脚本直接 docker compose up。
  - 路径按宿主系统适配：Linux 下原样使用，Windows 下含盘符的路径由脚本自动转换；Docker 不限具体实现。
EOF
}

MODE="check"
DRY_RUN=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --check)    MODE="check"; shift ;;
        --run)      MODE="run"; shift ;;
        --dry-run)  DRY_RUN=1; shift ;;
        --env-file) ENV_FILE="${2:-}"; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

log()  { echo "==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARN:  $*" >&2; }

[ -f "$ENV_FILE" ]      || die "env 文件不存在: $ENV_FILE"
[ -f "$COMPOSE_FILE" ]  || die "compose 不存在: $COMPOSE_FILE"

# 读取单个 key（不 source 整个 .env，避免无关变量干扰）。
env_get() {
    grep -E "^${1}=" "$ENV_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r'
}

DATA_DIR_RAW="$(env_get DATA_DIR)"
PGUSER="$(env_get PGSQL_USER)"
PGPASS="$(env_get PGSQL_PASS)"
PROJECT_NAME="$(env_get PROJECT_NAME)"
[ -n "$DATA_DIR_RAW" ] || die "env 缺 DATA_DIR"
[ -n "$PGUSER" ]       || die "env 缺 PGSQL_USER"
[ -n "$PGPASS" ]       || die "env 缺 PGSQL_PASS"
[ -n "$PROJECT_NAME" ] || die "env 缺 PROJECT_NAME（Docker Compose 栈名）"

# 关键转换 1：解开 .env 里的 \\ -> \（.env 存的是 E:\\Storage\\GsApi\\）。
DATA_DIR="${DATA_DIR_RAW//\\\\/\\}"
# 关键转换 2：\ -> /，并去掉尾部 /，得到 E:/Storage/GsApi（compose 挂载源用正斜杠最稳）。
DATA_DIR="${DATA_DIR//\\//}"
DATA_DIR="${DATA_DIR%/}"
[ -n "$DATA_DIR" ] || die "DATA_DIR 转换后为空: $DATA_DIR_RAW"

# POSIX 路径 (/e/...) -> Windows 正斜杠路径 (E:/...)，供 docker cp 目标使用。
to_win_path() {
    local p="$1"
    if [[ "$p" =~ ^/([A-Za-z])/(.*)$ ]]; then
        printf '%s:/%s' "$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:lower:]' '[:upper:]')" "${BASH_REMATCH[2]}"
    else
        printf '%s' "$p"
    fi
}

# compose 文件路径同样要转成 Windows 路径：
# 正式运行分支带 MSYS2_ARG_CONV_EXCL='*'，POSIX 路径 /e/... 不会被 MSYS 转换，
# 直接传给 Windows 原生 docker 会被解析成 E:\e\... 而找不到文件。
COMPOSE_FILE_WIN="$(to_win_path "$COMPOSE_FILE")"

# PG15 工具链导出目录：放项目根 .cache/pg-upgrade-15-19/（已 gitignore）。
INSTALL_ROOT="$PROJECT_ROOT/.cache/pg-upgrade-15-19/pg15-install"
PG15_LIB_DIR="$INSTALL_ROOT/usr-lib"      # 挂到容器 /usr/lib/postgresql/15（含 bin/ + lib/）
PG15_SHARE_DIR="$INSTALL_ROOT/usr-share"  # 挂到容器 /usr/share/postgresql/15
PG15_LIB_DIR_WIN="$(to_win_path "$PG15_LIB_DIR")"
PG15_SHARE_DIR_WIN="$(to_win_path "$PG15_SHARE_DIR")"

echo "--- 路径解析 ---"
echo "  MODE             = $MODE"
echo "  DATA_DIR (.env)  = $DATA_DIR_RAW"
echo "  DATA_DIR (转换后)= $DATA_DIR"
echo "  PGSQL_USER       = $PGUSER"
echo "  PROJECT_NAME     = $PROJECT_NAME (栈名)"
echo "  PG15_LIB_DIR     = $PG15_LIB_DIR_WIN"
echo "  PG15_SHARE_DIR   = $PG15_SHARE_DIR_WIN"
echo "  PROJECT_ROOT     = $PROJECT_ROOT"

# 注入 compose 的变量（compose 只读 shell 环境，不读子目录 .env）。
export DATA_DIR
export PGSQL_USER="$PGUSER"
export PGSQL_PASS="$PGPASS"
# compose 原生读取 COMPOSE_PROJECT_NAME 作为栈名（容器/网络前缀），复用 .env 的 PROJECT_NAME；
# PROJECT_NAME 自身也导出，供 compose 里容器名/hostname 前缀插值。
export PROJECT_NAME
export COMPOSE_PROJECT_NAME="$PROJECT_NAME"
export PG15_INSTALL_DIR="$PG15_LIB_DIR_WIN"
export PG15_SHARE_DIR="$PG15_SHARE_DIR_WIN"
export PG_UPGRADE_MODE="$MODE"

if [ "$DRY_RUN" -eq 1 ]; then
    log "dry-run: 跳过工具链导出与容器启动，仅显示 compose 插值结果"
    docker compose --project-directory "$SCRIPT_DIR" -f "$COMPOSE_FILE" config
    exit 0
fi

# 清理 pg15-toolchain 容器：导出中途失败或异常中断时按固定名删除，避免残留。
CTR_TOOLCHAIN="${PROJECT_NAME}-pg15-toolchain"
cleanup_toolchain() {
    docker rm -f "$CTR_TOOLCHAIN" >/dev/null 2>&1 || true
}

# 导出 PG15 完整安装目录：每次从镜像重导，不复用缓存。
# 不完整缓存（上次导出中途失败）会被误当成有效工具链，导致 PG15 二进制启动时
# 找不到 timezonesets 等 share 文件；每次重导从源头保证完整。
# 必须放到标准路径 /usr/lib/postgresql/15，PG15 二进制硬编码去那里找 lib。
log "从 postgres:15 导出 PG15 工具链到 $INSTALL_ROOT"
rm -rf "$PG15_LIB_DIR" "$PG15_SHARE_DIR"
mkdir -p "$PG15_LIB_DIR" "$PG15_SHARE_DIR"
cleanup_toolchain
trap cleanup_toolchain EXIT
# 先起固化容器（compose 里覆盖为常驻命令，不跑 postgres），再 docker exec 跑 tar，
# 绕开 docker cp 对逃逸符号链接的拦截：postgres:15 的
# /usr/share/postgresql/15/postgresql.conf.sample 指向目录外的
# ../postgresql.conf.sample，Linux 原生 Docker Engine 的 docker cp 会报 invalid symlink 并中断。
# tar 打包加 -h 解引用：该链接导出后悬空，MSYS2 的 tar 创建时会报 ENOENT；
# 解引用成普通文件跨平台一致，也不在导出目录里留下悬空链接。
# MSYS2_ARG_CONV_EXCL 防 Git Bash 改写 -C 的容器内路径和 Windows 路径；
# 宿主 tar 在子 shell 里 cd 到目标目录，避开 -C 的路径转换。
MSYS2_ARG_CONV_EXCL='*' docker compose -f "$COMPOSE_FILE_WIN" up -d pg15-toolchain
( cd "$PG15_LIB_DIR" && MSYS2_ARG_CONV_EXCL='*' docker exec "$CTR_TOOLCHAIN" tar -h -C /usr/lib/postgresql/15 -cf - . | tar -xf - )
( cd "$PG15_SHARE_DIR" && MSYS2_ARG_CONV_EXCL='*' docker exec "$CTR_TOOLCHAIN" tar -h -C /usr/share/postgresql/15 -cf - . | tar -xf - )
trap - EXIT
cleanup_toolchain
log "工具链导出完成: $INSTALL_ROOT"

log "启动 pg_upgrade 容器（模式=$MODE）"
if [ "$MODE" = "run" ]; then
    warn "确认备份已完成、旧集群已关闭、新目录为空"
fi

cd "$SCRIPT_DIR"
MSYS2_ARG_CONV_EXCL='*' docker compose -f "$COMPOSE_FILE_WIN" run --rm pg-upgrade
