#!/usr/bin/env bash
# ============ Rust 后端非交互部署 ============
#
# 供 CI 经 SSH 调用，也可手动执行。只做 docker pull 与 compose up，不在目标机构建。
# 前置：dataenv / redis / rustfs 栈已在运行（cargo make dataenv redis rustfs）。
#
# 用法：
#   tools/deploy-rust/deploy-rust.sh deploy [tag] [--env-file <path>]
#                                       tag 缺省取 .env 的 RUST_IMAGE_TAG，再缺省 latest
#   tools/deploy-rust/deploy-rust.sh --help
#
# 可选环境变量：
#   ENV_FILE                 默认读取的配置文件（--env-file 优先）
#   RUST_DEPLOY_BACKUP_DIR   设置后在部署前对 PostgreSQL 做一次 pg_dump（gzip）
#   RUST_DEPLOY_TIMEOUT      等待健康检查的秒数（默认 120）
#   RUST_DEPLOY_SKIP_PULL=1  跳过 docker pull（镜像已 docker load 进本地时使用）
#
# 退出码：0 健康；1 失败（已打印最近日志）。回滚 = 用上一个 tag 再跑一次。

set -euo pipefail

cd "$(dirname "$0")/../.."

COMPOSE_FILE="services/api-rust/compose.yaml"

usage() {
  cat <<'EOF'
用法：tools/deploy-rust/deploy-rust.sh deploy [tag] [--env-file <path>]

  deploy        拉取镜像并重建 ${PROJECT_NAME}-api-rust，等待健康检查通过
  tag           镜像 tag，缺省取 .env 的 RUST_IMAGE_TAG，再缺省 latest
  --env-file    项目配置文件，缺省 .env

可选环境变量：RUST_DEPLOY_BACKUP_DIR（部署前 pg_dump 到该目录）、
RUST_DEPLOY_TIMEOUT（等健康检查秒数，默认 120）、RUST_DEPLOY_SKIP_PULL=1（跳过拉取）。
EOF
}

if [[ $# -eq 0 || "$1" == "--help" || "$1" == "-h" ]]; then
  usage
  exit 0
fi

ENV_FILE="${ENV_FILE:-.env}"
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      [[ $# -ge 2 ]] || { echo "[ERROR] --env-file 需要路径参数" >&2; exit 1; }
      ENV_FILE="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

if [[ "${args[0]:-}" != "deploy" ]]; then
  echo "[ERROR] 未知子命令 '${args[0]:-}'，只支持 deploy" >&2
  usage >&2
  exit 1
fi

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] 缺少 ${ENV_FILE}，请先 cp .env.example .env 并填写配置" >&2
  exit 1
fi

# 读取 env 文件里某个键的值：不 source，避免执行文件里的任意内容。
env_value() {
  # tr -d '\r'：兼容 CRLF 的 env 文件与 Windows 下 docker.exe 的输出。
  grep -E "^[[:space:]]*(export[[:space:]]+)?${1}=" "$ENV_FILE" | tail -n 1 \
    | sed -E "s/^[[:space:]]*(export[[:space:]]+)?${1}=//; s/^[\"']//; s/[\"']\$//" | tr -d '\r'
}

PROJECT_NAME="$(env_value PROJECT_NAME)"
PROJECT_NAME="${PROJECT_NAME:-gsapi}"
CONTAINER="${PROJECT_NAME}-api-rust"
TAG="${args[1]:-$(env_value RUST_IMAGE_TAG)}"
TAG="${TAG:-latest}"
TIMEOUT="${RUST_DEPLOY_TIMEOUT:-120}"
IMAGE="ghcr.io/kongying-tavern/genshin-cloud-rust:${TAG}"
# 数据环境必须已在运行：PostgreSQL（含令牌会话）与 RustFS（启动期建桶 / 策略）。
DATA_CONTAINERS=("${PROJECT_NAME}-postgres" "${PROJECT_NAME}-rustfs")

compose() {
  docker compose --env-file "$ENV_FILE" -p "$PROJECT_NAME" -f "$COMPOSE_FILE" "$@"
}

health_of() {
  docker inspect --format '{{.State.Health.Status}}' "$1" 2>/dev/null | tr -d '\r' || echo missing
}

echo "[INFO] 项目 ${PROJECT_NAME}，镜像 ${IMAGE}"

for c in "${DATA_CONTAINERS[@]}"; do
  state="$(docker inspect --format '{{.State.Status}}' "$c" 2>/dev/null | tr -d '\r' || echo missing)"
  if [[ "$state" != "running" ]]; then
    echo "[ERROR] 容器 $c 状态为 ${state}，数据环境未就绪；请先 cargo make dataenv rustfs" >&2
    exit 1
  fi
done

if [[ -n "${RUST_DEPLOY_BACKUP_DIR:-}" ]]; then
  PG_USER="$(env_value PGSQL_USER)"
  PG_DB="$(env_value PGSQL_DB)"
  mkdir -p "$RUST_DEPLOY_BACKUP_DIR"
  BACKUP="$RUST_DEPLOY_BACKUP_DIR/${PG_DB:-genshin_map}-$(date +%Y%m%d-%H%M%S).sql.gz"
  echo "[INFO] 备份数据库到 ${BACKUP}"
  docker exec "${PROJECT_NAME}-postgres" pg_dump -U "$PG_USER" "$PG_DB" | gzip > "$BACKUP"
  ls -lh "$BACKUP"
fi

if [[ "${RUST_DEPLOY_SKIP_PULL:-}" == "1" ]]; then
  echo "[INFO] 跳过拉取（RUST_DEPLOY_SKIP_PULL=1），使用本地镜像"
else
  echo "[INFO] 拉取镜像 ..."
  compose pull api-rust
fi

RUNNING_ID="$(docker inspect --format '{{.Image}}' "$CONTAINER" 2>/dev/null | tr -d '\r' || true)"
NEW_ID="$(docker inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null | tr -d '\r' || true)"
if [[ -n "$RUNNING_ID" && "$RUNNING_ID" == "$NEW_ID" && "$(health_of "$CONTAINER")" == "healthy" ]]; then
  echo "[INFO] 镜像未变化且服务健康，跳过重建。"
  exit 0
fi

echo "[INFO] 重建 ${CONTAINER} ..."
RUST_IMAGE_TAG="$TAG" compose up -d --no-deps --force-recreate api-rust

echo "[INFO] 等待健康检查（最多 ${TIMEOUT}s）..."
deadline=$((SECONDS + TIMEOUT))
while (( SECONDS < deadline )); do
  state="$(health_of "$CONTAINER")"
  if [[ "$state" == "healthy" ]]; then
    echo "[OK] ${CONTAINER} 已就绪（${TAG}）"
    echo "     健康检查：curl -s http://127.0.0.1:$(env_value RUST_PORT)/.well-known/jwks.json"
    echo "     日志：docker compose --env-file ${ENV_FILE} -p ${PROJECT_NAME} -f ${COMPOSE_FILE} logs -f api-rust"
    exit 0
  fi
  sleep 5
done

echo "[ERROR] 健康检查超时，当前状态：${state:-unknown}" >&2
compose ps api-rust >&2 || true
compose logs --tail 50 api-rust >&2 || true
exit 1
