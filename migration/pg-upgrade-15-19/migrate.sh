#!/usr/bin/env bash
# ============================================================
# 全流程入口：PostgreSQL 15 -> 19 升级
#
# 本脚本自带全部阶段：
#   rename   备份原 PG15 目录到 postgresql15-backup，再把 postgresql 改名为 postgresql15
#   repair   动态发现并重建"文件缺失"的索引（读 postgresql15，需备份就位）
#   check    pg_upgrade --check 只读预检（调用 upgrade.sh）
#   upgrade  pg_upgrade --run 正式升级（--copy 复制数据文件，调用 upgrade.sh）
#   verify   定义级对象比对：函数体/序列当前值/视图/触发器/行数（调用 verify-objects.sh）
#   cutover  收尾清理：停临时容器 + 校验 PG19 + 删旧集群 postgresql15（需 --yes）；备份保留，不碰 compose、不启容器
#   stats    补做 pg_upgrade 未迁移的 statistics（19 起来后执行，可单独重跑）
#   rollback 停容器后删掉当前 PG19 数据，用备份覆盖恢复 postgresql/（需 --yes）；备份保留，不碰 compose、不启容器
#
# 谁是主库由部署的配置版本决定，不由脚本改 compose：PG 15 / 19 并存配置（升级 tag 对应内容）
# 里 PG 15 / 19 两个 service 并存、19 占 postgresql service 名、15 用 profile 隔离默认不启；cargo make 直接起 19。
# 阶段顺序：rename -> repair -> check -> upgrade -> verify -> cutover -> [部署升级版本、起 19] -> stats。
# 每一步都幂等，可单独重跑；cutover/rollback 会动数据目录/容器，需 --yes 确认。
#
# 数据布局：
#   旧目录 postgresql15           挂 PG15 容器 /var/lib/postgresql/data
#   新目录 postgresql             挂 PG19 容器 /var/lib/postgresql/19/docker（即 PGDATA 本身）
#   新数据直接落 postgresql/ 根（PG_VERSION 在 postgresql/PG_VERSION）
#   备份   postgresql15-backup     不被任何容器挂载，恢复源（cutover 后唯一保留的回退来源）
#   cutover 阶段会删除旧集群 postgresql15/；回退靠 backup，不靠旧集群
#
# 用法:
#   bash migration/pg-upgrade-15-19/migrate.sh <stage> [--yes] [--env-file <path>] [--verbose]
#   bash migration/pg-upgrade-15-19/migrate.sh --help
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"
COMPOSE_FILE="$SCRIPT_DIR/helpers/docker-compose.yaml"   # 迁移自己的 compose（中间容器 service 在此）

# 容器名由 load_env 按 .env 的 PROJECT_NAME 派生（前缀 = 栈名，Docker Desktop 才能
# 省略前缀显示），中间容器经本目录 compose 启停，落在 ${PROJECT_NAME} 栈下。
CTR_SRC=""                        # repair/verify 共用的源端临时 PG15 容器（${PROJECT}-pg-upgrade-src）
CTR_DST=""                        # verify 的目标临时 PG19 容器（${PROJECT}-pg-upgrade-dst）
CTR_OFFICIAL=""                   # 正式容器（${PROJECT}-postgres，来自 dataenv compose.yaml 的 container_name）

usage() {
    cat <<'EOF'
全流程：PostgreSQL 15 -> 19 数据库升级

用法:
  bash migration/pg-upgrade-15-19/migrate.sh <stage> [--yes] [--env-file <path>] [--verbose]
  bash migration/pg-upgrade-15-19/migrate.sh --help

阶段（按顺序，均可幂等重跑）:
  rename    备份原 PG15 目录，再把 postgresql 改名为 postgresql15
  repair    动态发现并重建物理文件缺失的索引（读 postgresql15，需备份就位）
  check     pg_upgrade --check 只读预检，不迁移数据
  upgrade   pg_upgrade --run 正式升级（--copy，需双份磁盘）
  verify    定义级对象比对（函数体/序列当前值/视图/触发器/行数）
  cutover   收尾清理：停临时容器 + 校验 PG19 + 删旧集群 postgresql15（备份保留）；不改 compose、不启容器。需 --yes
  stats     补做 pg_upgrade 未迁移的 statistics（19 起来后执行，可单独重跑）
  rollback  停容器后删当前 PG19 数据，再用 postgresql15-backup 覆盖恢复 postgresql/；备份保留、不删，不改 compose、不启容器。需 --yes

选项:
  --yes             cutover / rollback 的强制确认开关
  --env-file <path> 指定 .env（默认 <项目根>/.env）
  --verbose / -v    打印底层命令与输出（默认静默）

前置:
  - 已停掉所有写库应用与正式容器；旧目录 postgresql15 干净关闭（无 postmaster.pid）
  - 已走完 rename 与 repair，再执行 check / upgrade
  - 本机有官方镜像 postgres:15 / postgres:19

注意:
  - 升级引擎是 helpers/ 下的 upgrade.sh + docker-compose.yaml。
  - 路径按宿主系统适配：Linux 下原样使用，Windows 下含盘符的路径由脚本自动转换；Docker 不限具体实现。
EOF
}

STAGE="${1:-}"
case "$STAGE" in
    ""|-h|--help) usage; exit 0 ;;
esac
shift

ENV_OPT=""
YES=0
VERBOSE=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --env-file) ENV_OPT="${2:-}"; shift 2 ;;
        --yes)      YES=1; shift ;;
        --verbose|-v) VERBOSE=1; shift ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
ENV_FILE="${ENV_OPT:-$PROJECT_ROOT/.env}"

log()  { echo "==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARN:  $*" >&2; }

# verbose 开关：非 verbose 静默底层命令；Git Bash(MSYS) 下 /dev/stdout 等不可作
# 重定向目标，只有 /dev/null 可靠，故用 fd 复制（stdout->9, stderr->8）。
exec 9>&1 8>&2
run_quiet_all() {
    if [ "$VERBOSE" -eq 1 ]; then "$@" >&9 2>&8; else "$@" >/dev/null 2>&1; fi
}
# 必须显式 return 0：否则 VERBOSE=0 时 [ ... ] 返回 1，在 set -e 下会被判失败。
vlog() { if [ "$VERBOSE" -eq 1 ]; then echo "+   $*" >&8; fi; return 0; }

# Windows 路径 (E:\x) -> MSYS POSIX (/e/x)，仅用于宿主侧文件操作。
to_posix_path() {
    local p="$1"
    p="${p//\\//}"; p="${p%/}"
    if [[ "$p" =~ ^([A-Za-z]):/(.*)$ ]]; then
        p="/$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')/${BASH_REMATCH[2]}"
    fi
    printf '%s' "$p"
}
env_get() {
    local key="$1" val
    val=$(grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r') || true
    printf '%s' "$val"
}

load_env() {
    [ -f "$ENV_FILE" ] || die "env 文件不存在: $ENV_FILE"
    [ -f "$COMPOSE_FILE" ] || die "compose 不存在: $COMPOSE_FILE"

    DATA_DIR_RAW="$(env_get DATA_DIR)"
    PGUSER="$(env_get PGSQL_USER)"
    PGPASS="$(env_get PGSQL_PASS)"
    PROJECT="$(env_get PROJECT_NAME)"

    [ -n "$DATA_DIR_RAW" ] || die "env 缺 DATA_DIR"
    [ -n "$PGUSER" ]       || die "env 缺 PGSQL_USER"
    [ -n "$PGPASS" ]       || die "env 缺 PGSQL_PASS"
    [ -n "$PROJECT" ]      || PROJECT="gsapi"

    DATA_DIR="$(to_posix_path "$DATA_DIR_RAW")"
    OLD_DIR="$DATA_DIR/postgresql15"
    NEW_DIR="$DATA_DIR/postgresql"
    # 新布局：NEW_DIR 直接挂到容器 /var/lib/postgresql/19/docker（PG18+ 官方 PGDATA）。
    # 挂载点即 PGDATA，宿主数据直接落 NEW_DIR 根，PG_VERSION 在 NEW_DIR/PG_VERSION。
    NEW_PGDATA="$NEW_DIR"
    BACKUP_DIR="$DATA_DIR/postgresql15-backup"

    # 容器名前缀 = 栈名 = PROJECT_NAME（Docker Desktop 才能省略前缀显示）。
    CTR_SRC="${PROJECT}-pg-upgrade-src"
    CTR_DST="${PROJECT}-pg-upgrade-dst"
    CTR_OFFICIAL="${PROJECT}-postgres"

    # compose 挂载源用 Windows 正斜杠路径（与 upgrade.sh 一致），不让 compose 读 .env 的双反斜杠。
    COMPOSE_DATA_DIR="${DATA_DIR_RAW//\\\\/\\}"
    COMPOSE_DATA_DIR="${COMPOSE_DATA_DIR//\\//}"
    COMPOSE_DATA_DIR="${COMPOSE_DATA_DIR%/}"
}

# 经本目录 compose 启停中间容器：注入转换后的路径与 PROJECT_NAME 栈名，
# 容器带 com.docker.compose.project 标签、归到 ${PROJECT_NAME} 栈。
# compose 会解析整份文件（含不启动的 pg-upgrade service），故给 PG15_* 占位值，
# 否则空挂载源会让 `compose up` 报 "empty section between colons" 直接失败。
compose_ctr() {
    DATA_DIR="$COMPOSE_DATA_DIR" \
    PGSQL_USER="$PGUSER" \
    PGSQL_PASS="$PGPASS" \
    PROJECT_NAME="$PROJECT" \
    COMPOSE_PROJECT_NAME="$PROJECT" \
    PG15_INSTALL_DIR="$COMPOSE_DATA_DIR/__unused_pg15_install__" \
    PG15_SHARE_DIR="$COMPOSE_DATA_DIR/__unused_pg15_share__" \
    PG_UPGRADE_MODE="check" \
    docker compose --project-directory "$SCRIPT_DIR/helpers" -f "$COMPOSE_FILE" "$@"
}

container_running() { docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null | grep -q true; }
container_exists()  { docker inspect "$1" >/dev/null 2>&1; }

wait_ready() {
    local ctr="$1" user="$2" i
    vlog "等待容器就绪: $ctr"
    for i in $(seq 1 60); do
        if docker exec "$ctr" pg_isready -U "$user" >/dev/null 2>&1; then
            vlog "容器就绪: $ctr（第 ${i} 次）"
            return 0
        fi
        sleep 2
    done
    die "容器 $ctr 等待就绪超时"
}

require_yes() {
    [ "$YES" -eq 1 ] || die "此阶段会动数据目录/容器，需显式加 --yes 确认"
}

# 传给 upgrade.sh 的 env 参数（migrate.sh 的 --env-file 透传下去）。
RUN_ENV_ARG=()
[ -n "$ENV_OPT" ] && RUN_ENV_ARG=(--env-file "$ENV_FILE")

# ---------------------------------------------------------------- 临时容器管理
# 中间容器统一经本目录 compose 启停：先 rm 遗留再全新起，不复用、不 start 旧实例。
# compose 用 ${PROJECT_NAME} 作栈名（由本脚本注入 COMPOSE_PROJECT_NAME），容器带 stack
# 标签、归到该栈，Docker Desktop 里与正式容器同栈、省略前缀显示。
ensure_src_container() {
    log "启动源端临时 PG15 容器（compose service pg-upgrade-src，挂 $OLD_DIR）"
    vlog "执行: COMPOSE_PROJECT_NAME=$PROJECT docker compose up -d pg-upgrade-src（栈名取自 .env 的 PROJECT_NAME）"
    run_quiet_all compose_ctr rm -f -s pg-upgrade-src || true
    run_quiet_all compose_ctr up -d pg-upgrade-src
    wait_ready "$CTR_SRC" "$PGUSER"
}

# 停止源端临时容器，使 postgresql15 干净关闭（pg_upgrade 前置硬要求）。
stop_src_container() {
    if container_exists "$CTR_SRC"; then
        log "停止源端临时容器 $CTR_SRC（使旧集群干净关闭）"
        run_quiet_all compose_ctr stop pg-upgrade-src || true
        run_quiet_all compose_ctr rm -f -s pg-upgrade-src || true
    fi
    # docker stop 偶尔残留陈旧 postmaster.pid；此时旧集群确已关闭，删除安全。
    if [ -f "$OLD_DIR/postmaster.pid" ]; then
        warn "清理旧目录残留的 postmaster.pid（容器已停）"
        rm -f "$OLD_DIR/postmaster.pid"
    fi
}

ensure_dst_container() {
    log "启动目标临时 PG19 容器（compose service pg-upgrade-dst，挂 $NEW_DIR）"
    vlog "执行: COMPOSE_PROJECT_NAME=$PROJECT docker compose up -d pg-upgrade-dst（栈名取自 .env 的 PROJECT_NAME）"
    run_quiet_all compose_ctr rm -f -s pg-upgrade-dst || true
    run_quiet_all compose_ctr up -d pg-upgrade-dst
    wait_ready "$CTR_DST" "$PGUSER"
}

# 删除目标临时 PG19 容器（用完即销毁；下次要用时 ensure_dst_container 会重新起）。
stop_dst_container() {
    if container_exists "$CTR_DST"; then
        run_quiet_all compose_ctr rm -f -s pg-upgrade-dst || true
    fi
}

# 退出兜底：清掉本工具起的临时容器（幂等，已删则跳过）。正式容器不归本脚本创建，不碰。
# 每个阶段正常路径已自行清理；这里只兜住中途 die / 命令失败导致的残留。
cleanup_temp_containers() {
    stop_src_container >/dev/null 2>&1 || true
    stop_dst_container >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------- rename
stage_rename() {
    log "阶段: rename —— 先备份原 PG15 目录，再把 postgresql 改名为 postgresql15"
    local src="$NEW_DIR" dst="$OLD_DIR"
    if [ ! -e "$src" ] && [ -f "$dst/PG_VERSION" ]; then
        if [ -f "$BACKUP_DIR/PG_VERSION" ]; then
            log "已改名且恢复备份已就位，跳过"
        else
            warn "已改名但恢复备份不存在: $BACKUP_DIR（源目录已不在，无法补做）"
        fi
        return 0
    fi
    [ -f "$src/PG_VERSION" ] || die "源目录无 PG_VERSION: $src"
    [ "$(cat "$src/PG_VERSION")" = "15" ] || die "$src 不是 PG15 数据目录，拒绝改名"
    [ ! -e "$dst" ] || die "目标已存在，可能已改名过: $dst"
    if container_exists "$CTR_OFFICIAL" && container_running "$CTR_OFFICIAL"; then
        die "正式容器 $CTR_OFFICIAL 仍在运行，请先停机再改名"
    fi

    if [ -e "$BACKUP_DIR" ]; then
        [ -f "$BACKUP_DIR/PG_VERSION" ] || die "备份目录已存在但不是 PG15 数据目录: $BACKUP_DIR"
        log "恢复备份已存在，跳过复制: $BACKUP_DIR"
    else
        log "备份原 PG15 数据目录到 $BACKUP_DIR（用于恢复）"
        vlog "执行: cp -a $src $BACKUP_DIR"
        cp -a "$src" "$BACKUP_DIR"
        log "备份完成: $BACKUP_DIR ($(du -sh "$BACKUP_DIR" | cut -f1))"
    fi

    vlog "执行: mv $src $dst"
    mv "$src" "$dst"
    log "改名完成: postgresql -> postgresql15"
    log "下一步: repair"
}

# ---------------------------------------------------------------- repair
# 判据: relkind='i' AND relfilenode<>0 AND pg_relation_size(oid)=0 —— 文件丢失时
# pg_relation_size 返回 0，健康的空索引也占至少一页，不会误报。不写死库/表/索引名。
scan_missing_indexes() {
    local dbs db rows
    vlog "扫描库清单: SELECT datname FROM pg_database WHERE datallowconn"
    dbs=$(docker exec -e PGPASSWORD="$PGPASS" "$CTR_SRC" \
        psql -U "$PGUSER" -d postgres -Atc \
        "SELECT datname FROM pg_database WHERE datallowconn;" 2>/dev/null) || return 1
    vlog "可连接库: $(printf '%s' "$dbs" | tr '\n' ' ')"
    while IFS= read -r db; do
        [ -n "$db" ] || continue
        rows=$(docker exec -e PGPASSWORD="$PGPASS" "$CTR_SRC" \
            psql -U "$PGUSER" -d "$db" -Atc \
            "SELECT current_database()||'|'||oid||'|'||relname||'|'||relfilenode \
             FROM pg_class WHERE relkind='i' AND relfilenode<>0 AND pg_relation_size(oid)=0;" \
            2>/dev/null) || continue
        if [ -n "$rows" ]; then
            vlog "库 [$db] 命中: $(printf '%s' "$rows" | tr '\n' ' ')"
            printf '%s\n' "$rows"
        fi
    done <<< "$dbs"
}

stage_repair() {
    log "阶段: repair —— 检查恢复备份，动态发现并重建缺失索引"
    [ -f "$OLD_DIR/PG_VERSION" ] || die "迁移来源无 PG_VERSION: $OLD_DIR"
    [ "$(cat "$OLD_DIR/PG_VERSION")" = "15" ] || die "$OLD_DIR 不是 PG15 数据目录"
    [ -f "$BACKUP_DIR/PG_VERSION" ] || die "恢复备份不存在或不是 PG15: $BACKUP_DIR"
    [ "$(cat "$BACKUP_DIR/PG_VERSION")" = "15" ] || die "恢复备份不是 PG15: $BACKUP_DIR"
    log "恢复备份就位: $BACKUP_DIR"
    ensure_src_container

    log "扫描所有库的索引（catalog 有记录但 pg_relation_size=0 视为文件缺失）"
    local broken rows dbs_to_fix db qdb
    broken="$(scan_missing_indexes)"
    if [ -z "$broken" ]; then
        log "未发现缺失索引，无需重建 ✓"
    else
        echo "--- 缺失索引（库|oid|索引名|relfilenode）---"
        printf '%s\n' "$broken"
        dbs_to_fix="$(printf '%s\n' "$broken" | cut -d'|' -f1 | sort -u)"
        while IFS= read -r db; do
            [ -n "$db" ] || continue
            qdb="$(docker exec -e PGPASSWORD="$PGPASS" "$CTR_SRC" \
                psql -U "$PGUSER" -d postgres -Atc "SELECT quote_ident('$db');")"
            log "重建库 [$db] 的全部索引: REINDEX DATABASE $qdb"
            vlog "执行: docker exec ... psql -d $db -c 'REINDEX DATABASE $qdb;'"
            # REINDEX DATABASE 只能重建当前连接的库，必须 -d "$db" 连到目标库。
            if [ "$VERBOSE" -eq 1 ]; then
                docker exec -e PGPASSWORD="$PGPASS" "$CTR_SRC" \
                    psql -U "$PGUSER" -d "$db" -v ON_ERROR_STOP=1 -c "REINDEX DATABASE $qdb;" \
                    2>&1 || true
            else
                docker exec -e PGPASSWORD="$PGPASS" "$CTR_SRC" \
                    psql -U "$PGUSER" -d "$db" -v ON_ERROR_STOP=1 -c "REINDEX DATABASE $qdb;" \
                    2>&1 | grep -v -E 'WARNING|DETAIL|HINT|Rebuild' || true
            fi
        done <<< "$dbs_to_fix"

        log "复查"
        rows="$(scan_missing_indexes)"
        if [ -n "$rows" ]; then
            echo "--- 重建后仍缺失 ---"; printf '%s\n' "$rows"
            die "仍有缺失索引，不要继续 upgrade；可用 $BACKUP_DIR 恢复后重试"
        fi
        log "缺失索引已全部重建 ✓"
    fi
    # repair 起的源端容器用完即停，使旧集群干净关闭（pg_upgrade 前置要求），
    # 也避免单独跑 repair 后残留容器占着 postgresql15/。后续阶段开头的 stop 为幂等兜底。
    stop_src_container
    log "下一步: check"
}

# ---------------------------------------------------------------- check / upgrade
# pg_upgrade 要求旧集群干净关闭；开头 stop 是兜底，防上次异常中断残留的源容器。
stage_check() {
    log "阶段: check —— pg_upgrade --check 只读预检（不迁移数据）"
    [ -f "$OLD_DIR/PG_VERSION" ] || die "旧目录无 PG_VERSION，先执行 rename"
    stop_src_container

    # check 会 initdb 一个空的新集群作为预检目标（见 pg-upgrade-entry.sh）。
    # 这是临时产物，跑完必须清理，否则 --run 复用它时会被 stage_upgrade 的
    # "已初始化"保护检查拦住，逼出人工清空。entry 本就设计成 check/run 复用
    # 同一空集群，这里让 check 自己擦干净屁股，upgrade 面对空目录即可。
    # 只在"本次 check 之前 NEW_PGDATA 不存在"时清理，避免误删已有的真实数据。
    local pre_existed=0
    if [ -f "$NEW_PGDATA/PG_VERSION" ]; then pre_existed=1; fi

    # 先捕获 check 返回码，不让 set -e 提前退出：无论 check 成败都要清掉本次
    # initdb 的空壳，否则失败一次后下次 check 会 pre_existed=1 而只告警、逼出人工清空。
    local check_rc=0
    bash "$SCRIPT_DIR/helpers/upgrade.sh" --check "${RUN_ENV_ARG[@]}" || check_rc=$?

    if [ "$pre_existed" -eq 0 ] && [ -f "$NEW_PGDATA/PG_VERSION" ]; then
        log "清理 check 阶段 initdb 的临时空集群 $NEW_PGDATA（避免阻塞 upgrade）"
        rm -rf "$NEW_PGDATA"
        rmdir "$NEW_DIR" 2>/dev/null || true
        log "临时空集群已清理；upgrade 无需手动清空新目录"
    elif [ "$pre_existed" -eq 1 ]; then
        warn "check 前新目录已存在（PG_VERSION=$(cat "$NEW_PGDATA/PG_VERSION" 2>/dev/null)），未自动清理；"
        warn "若这是上次真实升级的数据，先确认无需保留，再手动清空 $NEW_DIR 后执行 upgrade"
    fi

    [ "$check_rc" -eq 0 ] || die "check 未通过（退出码 $check_rc），本次空壳已清理，修正后可干净重跑"
    log "check 已通过（退出码 0），下一步可执行 upgrade"
}

stage_upgrade() {
    log "阶段: upgrade —— pg_upgrade --run 正式升级（--copy）"
    warn "确认已完成备份、旧集群干净关闭、新目录为空；--copy 需双份磁盘"
    [ -f "$OLD_DIR/PG_VERSION" ] || die "旧目录无 PG_VERSION，先执行 rename"
    [ ! -e "$NEW_PGDATA/PG_VERSION" ] || die "$NEW_PGDATA 已初始化，请先清空 postgresql 目录"
    stop_src_container
    bash "$SCRIPT_DIR/helpers/upgrade.sh" --run "${RUN_ENV_ARG[@]}"
    log "下一步: verify（定义级验证通过后才 cutover）"
}

# ---------------------------------------------------------------- verify
stage_verify() {
    log "阶段: verify —— 定义级对象比对（两端都是已起的 PG15/PG19 容器）"
    [ -f "$NEW_PGDATA/PG_VERSION" ] || die "新集群未就绪: $NEW_PGDATA，先执行 upgrade"
    [ "$(cat "$NEW_PGDATA/PG_VERSION")" = "19" ] || die "$NEW_PGDATA 不是 PG19"

    ensure_src_container
    ensure_dst_container
    # verify-objects.sh 读 .env 的用户/密码；用 VERIFY_ENV_FILE 透传 --env-file。
    # 先捕获比对结果，无论成败都清掉本阶段起的两端容器，避免残留占着数据目录。
    local verify_rc=0
    VERIFY_ENV_FILE="$ENV_FILE" bash "$SCRIPT_DIR/helpers/verify-objects.sh" "$CTR_SRC" "$CTR_DST" || verify_rc=$?
    stop_src_container
    stop_dst_container

    [ "$verify_rc" -eq 0 ] || die "定义级验证存在差异，不要 cutover"
    log "定义级验证全部通过 ✓  可继续 cutover"
}

# ---------------------------------------------------------------- stats
# pg_upgrade 不迁移 statistics，新库首启后计划器只能靠默认估算。
# 为什么不放 upgrade 阶段：pg_upgrade 要求两个集群都停止，且由一次性容器跑完即删，
# 那一刻没有可连接的 server；vacuumdb 必须连到已启动的新集群，故只能等 19 起来之后做。
stage_stats() {
    log "阶段: stats —— 补做 pg_upgrade 未迁移的统计信息"
    container_running "$CTR_OFFICIAL" || die "正式容器 $CTR_OFFICIAL 未运行，先用升级版本启动 19（cargo make app-java-up）"
    wait_ready "$CTR_OFFICIAL" "$PGUSER"

    log "vacuumdb --all --analyze-in-stages --missing-stats-only"
    docker exec -u postgres "$CTR_OFFICIAL" \
        vacuumdb -U "$PGUSER" --all --analyze-in-stages --missing-stats-only || return 1
    log "vacuumdb --all --analyze-only"
    docker exec -u postgres "$CTR_OFFICIAL" \
        vacuumdb -U "$PGUSER" --all --analyze-only || return 1
    log "统计信息补齐完成 ✓"
}

# ---------------------------------------------------------------- cutover
stage_cutover() {
    require_yes
    log "阶段: cutover —— 收尾清理 + 校验 + 删旧集群（不碰 compose、不启容器；需 --yes 已确认）"
    [ -f "$NEW_PGDATA/PG_VERSION" ] || die "$NEW_PGDATA 未初始化，先执行 upgrade"
    [ "$(cat "$NEW_PGDATA/PG_VERSION")" = "19" ] || die "$NEW_PGDATA 不是 PG19"

    # 删旧集群前必须确认备份就位——备份是 cutover 后唯一的回退来源。
    [ -f "$BACKUP_DIR/PG_VERSION" ] || die "恢复备份不存在或不是 PG 数据目录: $BACKUP_DIR"
    [ "$(cat "$BACKUP_DIR/PG_VERSION")" = "15" ] || die "恢复备份不是 PG15: $BACKUP_DIR"

    # 谁是主库由部署的配置版本决定：部署 PG 15 / 19 并存配置后 compose 里 19 占
    # postgresql service 名、15 用 profile 隔离。脚本不改 compose；数据目录必须
    # 没有容器占用，否则 cargo make 起 19 会冲突、也无法删旧集群。各阶段已自清，
    # 这里兜底清掉异常中断可能残留的容器。
    log "兜底清理可能残留的临时容器（释放数据目录）"
    stop_src_container
    stop_dst_container

    log "校验新数据目录版本: $NEW_PGDATA/PG_VERSION = $(cat "$NEW_PGDATA/PG_VERSION")"

    # 回退靠 backup，不靠旧集群；verify 已过、备份已确认，旧集群可以删。
    if [ -e "$OLD_DIR" ]; then
        log "删除旧集群目录 $OLD_DIR（回退源是备份 $BACKUP_DIR，已确认就位）"
        rm -rf "$OLD_DIR"
    fi

    log "收尾完成。下一步：部署升级 tag 版本，cargo make app-java-up 直接起 19，再执行 stats 补统计"
    log "数据层终态: postgresql(PG19) + postgresql15-backup(回退源)；postgresql15 已删除"
}

# ---------------------------------------------------------------- rollback
stage_rollback() {
    require_yes
    log "阶段: rollback —— 停容器后用备份恢复 postgresql/ 数据目录（不碰 compose、不启容器；需 --yes 已确认）"
    [ -f "$BACKUP_DIR/PG_VERSION" ] || die "恢复备份不存在或不是 PG 数据目录: $BACKUP_DIR"
    [ "$(cat "$BACKUP_DIR/PG_VERSION")" = "15" ] || die "恢复备份不是 PG15: $BACKUP_DIR"

    # 数据目录正被容器占用时 cp -a 会写坏数据，必须先停所有挂 postgresql/ 的容器。
    log "停止相关容器（正式容器 + 可能残留的临时容器）"
    stop_src_container
    stop_dst_container
    if container_exists "$CTR_OFFICIAL" && container_running "$CTR_OFFICIAL"; then
        die "正式容器 $CTR_OFFICIAL 仍在运行，先停应用与容器再 rollback（数据目录被占用无法安全替换）"
    fi
    run_quiet_all docker rm -f "$CTR_OFFICIAL" || true

    # 用备份数据替换原有数据：先删掉当前 PG19 数据目录，再从干净的备份复制成 postgresql/。
    # 回退是因为数据有问题，PG19 现场留着也没用，所以不保留；备份本身不删，保持原样。
    # 恢复源是 postgresql15-backup：rename 时复制、从未被容器挂载，是干净的 PG15 数据。
    if [ -e "$NEW_DIR" ]; then
        log "删除当前 PG19 数据目录 $NEW_DIR（回退是因为数据有问题，不留现场）"
        rm -rf "$NEW_DIR"
    fi
    log "从备份恢复: $BACKUP_DIR -> $NEW_DIR"
    cp -a "$BACKUP_DIR" "$NEW_DIR"
    [ "$(cat "$NEW_DIR/PG_VERSION" 2>/dev/null)" = "15" ] || die "恢复后校验失败：$NEW_DIR 不是 PG15"

    log "数据回退完成: postgresql/ 已是 PG15 数据目录"
    log "下一步：部署升级前的版本配置（旧 compose 的 postgresql service 变回 postgres:15），cargo make app-java-up 启动"
    log "配置回退由部署流程完成（把旧版配置发布上去，不要求部署机有 git），脚本不改 compose；备份 $BACKUP_DIR 保留原样"
}

load_env

# 注册退出兜底：任何阶段中途失败退出，都清掉本工具的临时容器，避免残留占着数据目录。
# 正常路径各阶段已自行清理，此处幂等再清一次无副作用。
trap cleanup_temp_containers EXIT

case "$STAGE" in
    rename)   stage_rename   ;;
    repair)   stage_repair   ;;
    check)    stage_check    ;;
    upgrade)  stage_upgrade  ;;
    verify)   stage_verify   ;;
    cutover)  stage_cutover  ;;
    stats)    stage_stats    ;;
    rollback) stage_rollback ;;
    *) echo "未知 stage: $STAGE" >&2
       echo "可用: rename | repair | check | upgrade | verify | cutover | stats | rollback" >&2
       echo "完整说明: bash migration/pg-upgrade-15-19/migrate.sh --help" >&2
       exit 2 ;;
esac
