#!/usr/bin/env bash
# ============================================================
# 定义级对象比对（第八章验证标准）。
#
# 这里验"对不对"而不只是"在不在"——
#   函数/过程: prokind + pg_get_functiondef(prosrc/参数/返回类型) + owner + SECDEF
#   序列:      schema.name + last_value + is_called（当前值）
#   视图:      pg_get_viewdef（定义）
#   触发器:    pg_get_triggerdef（定义，已完整）
#   表数据:    每表真实行数
#
# 用法:
#   bash verify-objects.sh <源容器> <目标容器> [输出目录]
#   - 源/目标是两个已从宿主机数据目录起好的 postgres 容器（同 .env 用户/密码）
#   - 输出目录默认 <项目根>/.cache/pg-upgrade-15-19/verify
#   - 逐库导出两端清单并 diff；全一致 exit 0，有差异 exit 1
#
# 为什么独立成脚本：定义级验证要同时连源端(PG15)和目标端(PG19)两个容器。
# verify 阶段由 migrate.sh 起好两端容器后直接比对。--export-only 分段模式
# 供"源端事后不可连"的场合使用：升级前后分别取快照再比对。
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# 默认读项目根 .env；migrate.sh 用 --env-file 时通过 VERIFY_ENV_FILE 透传。
ENV_FILE="${VERIFY_ENV_FILE:-$PROJECT_ROOT/.env}"
OUT="$PROJECT_ROOT/.cache/pg-upgrade-15-19/verify"

MODE="compare"; SRC=""; DST=""
if [ "${1:-}" = "--export-only" ]; then
    # 分段模式：只导出单端到 OUT/<标签>，供 --run 前后分别取快照。
    MODE="export"; SRC="${2:-}"; LABEL="${3:-}"
    [ -n "$SRC" ] && [ -n "$LABEL" ] || { echo "用法: verify-objects.sh --export-only <容器> <src|dst>" >&2; exit 2; }
else
    SRC="${1:-}"; DST="${2:-}"
    [ -n "$SRC" ] && [ -n "$DST" ] || { echo "用法: verify-objects.sh <源容器> <目标容器> [--export-only ...]" >&2; exit 2; }
fi
[ -f "$ENV_FILE" ] || { echo "env 不存在: $ENV_FILE" >&2; exit 1; }

env_get() { grep -E "^${1}=" "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '\r'; }
PGUSER="$(env_get PGSQL_USER)"; PGPASS="$(env_get PGSQL_PASS)"
mkdir -p "$OUT"

# DBA_SQL: 库清单（含 owner）
DBA_SQL="SELECT datname || '|' || pg_get_userbyid(datdba) FROM pg_database WHERE datistemplate=false ORDER BY datname;"
# 定义级 SQL（逐库）
TABLES_SQL="SELECT quote_ident(schemaname)||'.'||quote_ident(tablename) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"
VIEWS_SQL="SELECT quote_ident(n.nspname)||'.'||quote_ident(c.relname)||'|'||pg_get_viewdef(c.oid,true) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind='v' AND n.nspname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"
# 注意：pg_sequences 视图没有 is_called 列，不能直接读当前值。
# 序列当前值必须查序列对象本身：SELECT last_value,is_called FROM <schema>.<seq>。
SEQS_LIST_SQL="SELECT quote_ident(schemaname)||'.'||quote_ident(sequencename) FROM pg_sequences WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"
FUNCS_SQL="SELECT quote_ident(n.nspname)||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')'||'|'||p.prokind::text||'|'||CASE WHEN p.prosecdef THEN 'SECDEF' ELSE 'INVOKER' END||'|'||pg_get_userbyid(p.proowner)||'|'||pg_get_functiondef(p.oid) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"
TRIGS_SQL="SELECT quote_ident(n.nspname)||'.'||quote_ident(c.relname)||'|'||quote_ident(t.tgname)||'|'||t.tgenabled::text||'|'||pg_get_triggerdef(t.oid) FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE NOT t.tgisinternal AND n.nspname NOT IN ('pg_catalog','information_schema') ORDER BY 1;"

# 执行查询并输出 stdout。collation 版本警告写在 stderr，psql 退出码仍为 0；
# 而连接失败（库不存在/认证失败/容器未就绪）退出码非 0 且 stdout 为空。
# 因此非零但 stdout 有内容仍容忍（个别告警场景），非零且无输出则判为失败，
# 避免把"连不上"伪装成空结果，导致两端 diff 全空的假通过。
q() {
    local out rc
    # 显式 -h 走 TCP。源端旧集群 pg_hba 的 local 规则是 peer，容器内系统用户与业务
    # 用户不同名，socket 连接会被 peer 认证拒绝。PGPASSWORD 只对 TCP 的 scram 规则生效。
    out="$(docker exec -e PGPASSWORD="$PGPASS" "$1" psql -h 127.0.0.1 -U "$PGUSER" -d "$2" -Atc "$3" 2>/dev/null)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
        echo "ERROR: 查询失败（容器 $1 / 库 $2 / rc=$rc），拒绝生成空快照" >&2
        return 1
    fi
    printf '%s\n' "$out"
}

# 导出单个容器的对象清单到 <dir>
export_side() {
    local ctr="$1" dir="$2" db line tables count_sql
    mkdir -p "$dir"
    q "$ctr" postgres "$DBA_SQL" > "$dir/databases.txt"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        db="${line%%|*}"
        [ "$db" = "postgres" ] && continue
        q "$ctr" "$db" "$TABLES_SQL"  > "$dir/${db}.tables.txt"
        q "$ctr" "$db" "$VIEWS_SQL"   > "$dir/${db}.views.txt"
        # 序列：逐对象读 last_value/is_called（pg_sequences 无 is_called 列）。
        : > "$dir/${db}.sequences.txt"
        local seq
        while IFS= read -r seq; do
            [ -n "$seq" ] || continue
            local val
            val="$(q "$ctr" "$db" "SELECT last_value::text||'|'||is_called::text FROM $seq" 2>/dev/null)"
            printf '%s|%s\n' "$seq" "$val" >> "$dir/${db}.sequences.txt"
        done < <(q "$ctr" "$db" "$SEQS_LIST_SQL")
        q "$ctr" "$db" "$FUNCS_SQL"   > "$dir/${db}.functions.txt"
        q "$ctr" "$db" "$TRIGS_SQL"   > "$dir/${db}.triggers.txt"
        # 每表真实行数：拼成一次性 UNION ALL 查询
        tables="$(q "$ctr" "$db" "$TABLES_SQL")"
        count_sql=""
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            if [ -n "$count_sql" ]; then count_sql="$count_sql UNION ALL "; fi
            # t 形如 "schema"."table"（已 quote_ident，双引号已处理）。但作为单引号
            # 字符串字面量输出时，表名里的单引号仍需翻倍转义，否则会截断 SQL 字面量。
            local t_lit="${t//\'/\'\'}"
            count_sql="${count_sql}SELECT '${t_lit}' AS obj, count(*) FROM ${t}"
        done <<< "$tables"
        if [ -n "$count_sql" ]; then
            q "$ctr" "$db" "$count_sql" | sort > "$dir/${db}.rowcounts.txt"
        else
            : > "$dir/${db}.rowcounts.txt"
        fi
        echo "  [$db] 导出完成"
    done < "$dir/databases.txt"
}

# 比对两端
compare() {
    local a="$1" b="$2" rc=0 f files
    echo "=== 比对: $a vs $b ==="
    # 关键：必须在两端目录"内部"枚举 .txt 再取并集。
    # 不能在 CWD 用 *.tables.txt 这类裸 glob——它会在当前目录展开，
    # 而当前目录（项目根）并没有这些文件，导致除 databases.txt 外全部被跳过，
    # 形成"只比了 1 个文件却报全部通过"的假阳性。取并集还能发现某端缺文件的情形。
    files="$( { (cd "$a" && ls -1 *.txt 2>/dev/null); (cd "$b" && ls -1 *.txt 2>/dev/null); } | sort -u )"
    for f in $files; do
        if [ ! -e "$a/$f" ] || [ ! -e "$b/$f" ]; then
            echo "  ✗ $f 单端缺失: src=$([ -e "$a/$f" ] && echo 有 || echo 无) dst=$([ -e "$b/$f" ] && echo 有 || echo 无)"
            rc=1
        elif diff -q "$a/$f" "$b/$f" >/dev/null 2>&1; then
            echo "  ✓ $f ($(grep -c . "$a/$f" 2>/dev/null || true) 行)"
        else
            echo "  ✗ $f 差异:"
            diff "$a/$f" "$b/$f" | head -30 || true
            rc=1
        fi
    done
    # 防御：一个文件都没比到也要失败，避免再次静默假通过。
    [ -n "$files" ] || { echo "  ✗ 未找到任何 .txt 快照，拒绝判定通过" >&2; rc=1; }
    return $rc
}

if [ "$MODE" = "export" ]; then
    echo "==> 导出 [$SRC] 到 $OUT/$LABEL"
    export_side "$SRC" "$OUT/$LABEL"
    echo "==> 导出完成: $OUT/$LABEL"
else
    echo "==> 导出源端 [$SRC] 到 $OUT/src"
    export_side "$SRC" "$OUT/src"
    echo "==> 导出目标端 [$DST] 到 $OUT/dst"
    export_side "$DST" "$OUT/dst"
    echo ""
    compare "$OUT/src" "$OUT/dst"
fi
