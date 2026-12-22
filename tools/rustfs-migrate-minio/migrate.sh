#!/usr/bin/env bash
# ============================================================
# MinIO 到 RustFS 的数据迁移与校验
#
# 用固化容器里镜像内置的 rc 通过 S3 API 复制对象，不读取 MinIO 数据目录。
# 容器定义在 helpers/docker-compose.yaml，归 ${PROJECT_NAME} 栈、固定名、常驻命令，
# 由脚本 docker exec 进去跑 rc，用完清理。迁移只处理对象数据。桶策略、服务账号、
# 通知等初始化项由 rustfs-init 从 .env 重建。
#
# 子命令:
#   migrate  用 rc mirror --overwrite 复制对象，只补差异，重复执行安全
#   verify   用 rc diff -r 校验两端，一致退出 0，有差异退出 1
#
# 这是绑定当前部署的专有工具，两端连接信息全部从 .env 读取，可用 --env-file 覆盖路径。
# 缺少必要变量直接报错，不做交互输入，也不接受逐个连接参数。
# 发布后在 main 分支打 git tag s3/rustfs-migrate-minio，本工具只保证在该 tag 对应的
# commit 上执行正常，其他 commit 不保证。
#
# 用法:
#   bash tools/rustfs-migrate-minio/migrate.sh migrate [--dry-run]
#   bash tools/rustfs-migrate-minio/migrate.sh verify
#   bash tools/rustfs-migrate-minio/migrate.sh --help
#
# Windows / Git Bash (MSYS2) 处理:
#   - docker exec 参数里的 /usr/bin/rc 会被 MSYS2 改写成 Windows 路径，使容器找不到。
#     用 MSYS_NO_PATHCONV=1 关闭路径转换，用 MSYS2_ARG_CONV_EXCL='*' 排除参数转换。
#   - 这两个变量只加在 docker 调用处，不全局 export，避免影响其他命令。
#   - 凭证含 / 与 @ 等字符须按 URI 编码，否则 S3 CLI 会按分隔符解析错位。
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"
COMPOSE_FILE="$SCRIPT_DIR/helpers/docker-compose.yaml"

SERVICE="rustfs-migrate-minio"
PROJECT=""                    # load_env 里从 .env 取，缺失兜底 gsapi
CTR=""                        # load_env 里按 PROJECT 派生: ${PROJECT}-${SERVICE}
RC="/usr/bin/rc"

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
usage_error() { echo "ERROR: $*" >&2; usage >&2; exit 2; }

env_get() {
  local key="$1" val
  val=$(grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r') || true
  printf '%s' "$val"
}

usage() {
  cat <<'EOF'
用法:
  bash tools/rustfs-migrate-minio/migrate.sh <子命令> [选项]

子命令:
  migrate   从 MinIO 桶复制对象到 RustFS 桶
  verify    校验两端对象是否一致

无参数或传入 --help、-h 时显示本用法。

选项:
  --env-file <path>  .env 路径，默认 <项目根>/.env
  --dry-run          仅 migrate 子命令有效，只预览将要复制的对象，不执行复制
  --help, -h         显示帮助

两端连接信息全部从 .env 读取，缺少必要变量直接报错，不做交互输入。
读取 .env 时按 key 逐项提取，不 source 整个文件。

.env 中与本工具相关的变量:
  MINIO_PORT_API、MINIO_BUCKET_IMAGE、MINIO_KEY、MINIO_SECRET
  RUSTFS_PORT_API、RUSTFS_BUCKET_IMAGE、RUSTFS_SVC_KEY、RUSTFS_SVC_SECRET
地址由端口拼成 http://localhost:<port>，脚本会自动换成容器可访问的 host.docker.internal。

rc 的 alias 用大写。源端为 SRC，目标端为 DST，与 RC_HOST_SRC、RC_HOST_DST 对应。

rc 在 helpers/docker-compose.yaml 定义的固化容器里运行，容器归 ${PROJECT_NAME} 栈、
固定名，由脚本起停，用完清理。PROJECT_NAME 从 .env 读取，缺失时兜底为 gsapi。
EOF
}

DRY_RUN=0

if [ $# -eq 0 ]; then
  usage
  exit 0
fi

case "$1" in
  migrate|verify) COMMAND="$1"; shift ;;
  --help|-h) usage; exit 0 ;;
  *) usage_error "子命令只能是 migrate 或 verify，收到 $1" ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --env-file)
      [ $# -ge 2 ] || usage_error "$1 缺少取值"
      ENV_FILE="$2"
      shift 2
      ;;
    *) usage_error "未知参数 $1" ;;
  esac
done

# 依赖检查放在子命令解析之后，--help 与参数错误不触发。
for tool in docker jq; do
  command -v "$tool" >/dev/null 2>&1 || die "缺少依赖 $tool"
done

load_env() {
  [ -f "$ENV_FILE" ] || die "env 文件不存在: $ENV_FILE"
  [ -f "$COMPOSE_FILE" ] || die "compose 不存在: $COMPOSE_FILE"

  local src_port dst_port project
  src_port=$(env_get MINIO_PORT_API)
  dst_port=$(env_get RUSTFS_PORT_API)
  project=$(env_get PROJECT_NAME)
  SRC_BUCKET=$(env_get MINIO_BUCKET_IMAGE)
  SRC_KEY=$(env_get MINIO_KEY)
  SRC_SECRET=$(env_get MINIO_SECRET)
  DST_BUCKET=$(env_get RUSTFS_BUCKET_IMAGE)
  DST_KEY=$(env_get RUSTFS_SVC_KEY)
  DST_SECRET=$(env_get RUSTFS_SVC_SECRET)

  [ -n "$src_port" ]   || die "env 缺 MINIO_PORT_API"
  [ -n "$SRC_BUCKET" ] || die "env 缺 MINIO_BUCKET_IMAGE"
  [ -n "$SRC_KEY" ]    || die "env 缺 MINIO_KEY"
  [ -n "$SRC_SECRET" ] || die "env 缺 MINIO_SECRET"
  [ -n "$dst_port" ]   || die "env 缺 RUSTFS_PORT_API"
  [ -n "$DST_BUCKET" ] || die "env 缺 RUSTFS_BUCKET_IMAGE"
  [ -n "$DST_KEY" ]    || die "env 缺 RUSTFS_SVC_KEY"
  [ -n "$DST_SECRET" ] || die "env 缺 RUSTFS_SVC_SECRET"

  [ -n "$project" ] || project="gsapi"
  PROJECT="$project"
  SRC_URL="http://localhost:$src_port"
  DST_URL="http://localhost:$dst_port"
  CTR="${project}-${SERVICE}"
}

load_env

container_base() {
  local url="$1" scheme host port
  scheme=${url%%://*}
  case "$scheme" in
    http|https) ;;
    *) die "地址须以 http:// 或 https:// 开头: $url" ;;
  esac
  local rest="${url#*://}"
  host="${rest%%/*}"
  host="${host%%:*}"
  port="${rest#*:}"
  port="${port%%/*}"
  [ "$port" != "$rest" ] || port=""
  case "$host" in
    localhost|127.0.0.1|::1) host="host.docker.internal" ;;
  esac
  if [ -n "$port" ]; then
    printf '%s://%s:%s' "$scheme" "$host" "$port"
  else
    printf '%s://%s' "$scheme" "$host"
  fi
}

uri_encode() {
  jq -rn --arg v "$1" '$v | @uri'
}

build_conn() {
  local base="$1" key="$2" secret="$3" scheme authority
  scheme="${base%%://*}"
  authority="${base#*://}"
  printf '%s://%s:%s@%s' \
    "$scheme" "$(uri_encode "$key")" "$(uri_encode "$secret")" "$authority"
}

SRC_HOST="$(build_conn "$(container_base "$SRC_URL")" "$SRC_KEY" "$SRC_SECRET")"
DST_HOST="$(build_conn "$(container_base "$DST_URL")" "$DST_KEY" "$DST_SECRET")"

# 经本目录 compose 启停固化容器：注入 PROJECT_NAME 与 COMPOSE_PROJECT_NAME 作栈名，
# 容器带 stack 标签、归到 ${PROJECT_NAME} 栈，与正式容器同栈显示。
compose_ctr() {
  PROJECT_NAME="$PROJECT" \
  COMPOSE_PROJECT_NAME="$PROJECT" \
    docker compose --project-directory "$SCRIPT_DIR/helpers" -f "$COMPOSE_FILE" "$@"
}

# 起固化容器：先 rm 遗留再全新起，不复用旧实例。
start_ctr() {
  log "启动固化容器 $CTR"
  compose_ctr rm -f -s "$SERVICE" >/dev/null 2>&1 || true
  compose_ctr up -d "$SERVICE" >/dev/null 2>&1
}

# 退出兜底：按固定名清掉本工具起的固化容器，幂等，正式容器不归本脚本创建，不碰。
cleanup() {
  compose_ctr rm -f -s "$SERVICE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

run_rc() {
  local label="$1"; shift
  printf '\n--- %s ---\n' "$label"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' docker exec \
    -e "RC_HOST_SRC=$SRC_HOST" \
    -e "RC_HOST_DST=$DST_HOST" \
    "$CTR" "$RC" "$@"
}

SRC_TARGET="SRC/$SRC_BUCKET"
DST_TARGET="DST/$DST_BUCKET"

cmd_migrate() {
  log "从 MinIO 桶 $SRC_BUCKET 迁移到 RustFS 桶 $DST_BUCKET"
  if [ "$DRY_RUN" -eq 1 ]; then
    run_rc "dry-run" mirror --dry-run --summary "$SRC_TARGET" "$DST_TARGET"
    return
  fi
  run_rc "mirror" mirror --overwrite --summary "$SRC_TARGET" "$DST_TARGET"
}

cmd_verify() {
  log "校验两端对象一致性: $SRC_BUCKET <-> $DST_BUCKET"
  # diff 有差异时退出码为 1，属于正常的校验结果。
  # 退出码透传给调用方，便于 CI 判断。
  set +e
  run_rc "diff" diff -r "$SRC_TARGET" "$DST_TARGET"
  local rc_code=$?
  set -e
  return "$rc_code"
}

start_ctr

case "$COMMAND" in
  migrate) cmd_migrate ;;
  verify)  cmd_verify  ;;
esac
