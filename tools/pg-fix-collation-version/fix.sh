#!/usr/bin/env bash
# ============================================================
# 修复 PostgreSQL 数据库的 collation version 漂移
#
# 漂移原因：数据目录建库时的 libc 排序版本与当前镜像提供的版本不同
# （如 Debian bookworm 的 2.36 与 trixie 的 2.41，或换回 bookworm 后的反向漂移）。
# 排序规则变化会让依赖文本排序的 B-tree 索引顺序失效，REFRESH 只改版本号、
# 不修索引，因此必须先确认索引完好，再刷新版本号。脚本按当前镜像的 libc
# 版本探测与刷新，不写死具体版本号。
#
# 流程：检测版本差的库 -> 逐个探测文本索引（amcheck）-> 异常则 REINDEX -> REFRESH -> 验证
# 须显式指定 --report 或 --apply：前者只报告不改动，后者执行探测与修复。
#
# 用法:
#   bash tools/pg-fix-collation-version/fix.sh --report        # 只报告
#   bash tools/pg-fix-collation-version/fix.sh --apply         # 探测并修复
#   bash tools/pg-fix-collation-version/fix.sh --env-file <p>  # 指定 .env
#   bash tools/pg-fix-collation-version/fix.sh --help          # 显示说明（无参数同此）
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="${ENV_FILE:-$PROJECT_ROOT/.env}"

usage() {
    cat <<'EOF'
修复 PostgreSQL 数据库的 collation version 漂移

用法:
  bash tools/pg-fix-collation-version/fix.sh <--report|--apply> [--env-file <path>]
  bash tools/pg-fix-collation-version/fix.sh --help

行为:
  --report    只报告：列出版本不匹配的库及其文本索引，不改动任何数据。
  --apply     对每个不匹配的库，用 amcheck 探测文本索引；探测异常则
              REINDEX 该索引，随后 REFRESH 版本号，最后复查确认无残留。
              探测全部通过时只 REFRESH，不重建索引。

选项:
  --report           只报告，不改动数据
  --apply            执行探测与修复
  --env-file <path>  指定 .env（默认 <项目根>/.env，复用 PROJECT_NAME / PGSQL_USER / PGSQL_PASS）
  -h, --help         显示本说明

前置:
  - 正式容器 ${PROJECT_NAME}-postgres 正在运行
  - .env 含 PROJECT_NAME / PGSQL_USER / PGSQL_PASS
  - 建议先备份数据目录或做 pg_dump

注意:
  - REINDEX 用 CONCURRENTLY，不阻塞写入，但唯一索引若在新排序下出现
    重复值会失败并留下 INVALID 索引，此时脚本报错退出，需人工清理重复数据。
  - 排除约束索引不支持 CONCURRENTLY，需人工处理。
EOF
}

APPLY=0
MODE_SET=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --report)    APPLY=0; MODE_SET=1; shift ;;
        --apply)     APPLY=1; MODE_SET=1; shift ;;
        --env-file)  ENV_FILE="${2:-}"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# 未指定动作就打印说明，不误触发报告或修复。
if [ "$MODE_SET" -eq 0 ]; then
    usage
    exit 0
fi

log()  { echo "==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

[ -f "$ENV_FILE" ] || die "env 文件不存在: $ENV_FILE"

# 读取单个 key，不 source 整个 .env，避免无关变量干扰。
env_get() {
    grep -E "^${1}=" "$ENV_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r'
}

PROJECT_NAME="$(env_get PROJECT_NAME)"
PGUSER="$(env_get PGSQL_USER)"
PGPASS="$(env_get PGSQL_PASS)"
[ -n "$PROJECT_NAME" ] || die "env 缺 PROJECT_NAME"
[ -n "$PGUSER" ]       || die "env 缺 PGSQL_USER"
[ -n "$PGPASS" ]       || die "env 缺 PGSQL_PASS"

CTR="${PROJECT_NAME}-postgres"
docker inspect -f '{{.State.Running}}' "$CTR" 2>/dev/null | grep -q true \
    || die "容器 $CTR 未运行，先用 cargo make dataenv-up 启动"

# 容器内 OS 用户是 postgres，DB 角色是 $PGUSER，两者不同。
# 连接时版本未匹配会打印 WARNING，属预期噪音，过滤掉；查询结果走 stdout，错误走 stderr。
PSQL_ERR="$(mktemp)"
trap 'rm -f "$PSQL_ERR"' EXIT
FILTER_WARN='^(WARNING:  database .* has a collation version mismatch|DETAIL:  The database was created using collation version|HINT:  Rebuild all objects in this database)'
# 先用业务用户探测 oid 10 的 bootstrap superuser，之后统一以它执行维护操作。
# CREATE EXTENSION amcheck / bt_index_check / REFRESH COLLATION VERSION 都需 superuser，
# 而正式环境业务用户非 superuser；容器内 local 规则是 trust，走 socket 无需密码。
DBUSER="$PGUSER"
psql_q() {
    local db="$1" sql="$2" rc
    : > "$PSQL_ERR"
    docker exec -u postgres -e PGPASSWORD="$PGPASS" "$CTR" \
        psql -U "$DBUSER" -d "$db" -v ON_ERROR_STOP=1 -Atc "$sql" 2>"$PSQL_ERR"
    rc=$?
    [ -s "$PSQL_ERR" ] && grep -v -E "$FILTER_WARN" "$PSQL_ERR" >&2 || true
    return "$rc"
}

# 标识符加双引号，避免含大写时被折叠成小写；内部双引号翻倍转义。
sql_ident() {
    printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"
}

# schema.name 拆成两段分别引用，供 regclass 与 REINDEX 使用。
sql_qualified() {
    local head="${1%%.*}"
    if [ "$head" = "$1" ]; then
        sql_ident "$1"
    else
        printf '%s.%s' "$(sql_ident "$head")" "$(sql_ident "${1#*.}")"
    fi
}

# 探测真正的 superuser（oid 10 的 bootstrap superuser）作为维护连接用户。
# 业务用户在正式环境不是 superuser，但 pg_roles 对普通用户可读，能查出 oid 10 的角色名。
SUPERUSER="$(psql_q postgres "SELECT rolname FROM pg_roles WHERE oid = 10;")" || die "探测 superuser 失败"
[ -n "$SUPERUSER" ] || die "探测 superuser 为空"
DBUSER="$SUPERUSER"
log "以 superuser $DBUSER 执行维护连接"

# datcollversion 为空的库（如 template0）不参与版本追踪，须排除。
SQL_MISMATCH="SELECT datname, datcollversion, pg_database_collation_actual_version(oid) FROM pg_database WHERE datallowconn AND datcollversion IS NOT NULL AND datcollversion <> pg_database_collation_actual_version(oid) ORDER BY datname;"

# 依赖 libc/default 排序规则的非 C/POSIX 文本索引。
SQL_INDEXES="SELECT DISTINCT n.nspname || '.' || c.relname FROM (SELECT indexrelid, indrelid, indcollation[i] AS coll FROM pg_index, generate_subscripts(indcollation, 1) g(i)) s JOIN pg_collation co ON s.coll = co.oid JOIN pg_class c ON c.oid = s.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE co.collprovider IN ('d','c') AND co.collname NOT IN ('C','POSIX');"

log "检测 collation version 漂移（容器 $CTR）"
mismatch="$(psql_q postgres "$SQL_MISMATCH")" || die "检测查询失败"
if [ -z "$mismatch" ]; then
    log "无版本漂移，无需处理"
    exit 0
fi

while IFS='|' read -r db old actual; do
    [ -n "$db" ] || continue
    log "库 $db: 记录 $old, 系统 $actual"

    indexes="$(psql_q "$db" "$SQL_INDEXES")" || die "库 $db 索引查询失败"
    if [ -z "$indexes" ]; then
        echo "    无受影响的文本索引"
    else
        printf '%s\n' "$indexes" | while IFS= read -r idx; do echo "    文本索引: $idx"; done
    fi

    if [ "$APPLY" -eq 0 ]; then
        continue
    fi

    psql_q "$db" "CREATE EXTENSION IF NOT EXISTS amcheck;" >/dev/null \
        || die "库 $db 无法创建 amcheck 扩展"

    bad_idx=""
    if [ -n "$indexes" ]; then
        while IFS= read -r idx; do
            [ -n "$idx" ] || continue
            if probe_out="$(psql_q "$db" "SELECT bt_index_check('$(sql_qualified "$idx")'::regclass, true);" 2>&1)"; then
                log "  探测通过: $idx"
            else
                echo "  探测失败: $idx" >&2
                printf '%s\n' "$probe_out" | grep -E 'ERROR|XX002' >&2 || true
                bad_idx="$bad_idx $idx"
            fi
        done <<EOF
$indexes
EOF
    fi

    if [ -n "$bad_idx" ]; then
        for idx in $bad_idx; do
            if reindex_out="$(psql_q "$db" "REINDEX INDEX CONCURRENTLY $(sql_qualified "$idx");" 2>&1)"; then
                log "  重建完成: $idx"
            else
                echo "$reindex_out" >&2
                die "  重建失败: $idx（唯一索引可能有重复值，需人工清理后重试）"
            fi
        done
    fi

    psql_q "$db" "ALTER DATABASE $(sql_ident "$db") REFRESH COLLATION VERSION;" >/dev/null \
        || die "库 $db 刷新版本号失败"
    log "库 $db 已刷新版本号"
done <<EOF
$mismatch
EOF

if [ "$APPLY" -eq 0 ]; then
    log "报告模式，未做任何改动；确认后加 --apply 执行探测与修复"
    exit 0
fi

remaining="$(psql_q postgres "$SQL_MISMATCH")" || die "复查查询失败"
[ -z "$remaining" ] || { echo "$remaining"; die "仍有版本漂移未修复"; }
log "复查通过：无残留版本漂移"
