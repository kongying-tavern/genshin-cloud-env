#!/bin/sh
# ============================================================
# 容器内入口：initdb 新集群 + pg_upgrade（--check 或正式）
# 由 docker-compose.yaml 挂入并以 root 启动，脚本负责修属主后切到 postgres。
#
# 必须满足的配置约束（pg_upgrade --check 通过后即为有效配置）：
#   - 新集群 initdb 必须 --no-data-checksums（源库 data_checksums=off，PG19 默认 on）
#   - 新集群 bootstrap superuser 必须同名（源库用户，由 PGUSER 注入，不写死）
#   - PG15 安装目录挂标准路径 /usr/lib/postgresql/15，二进制才能找到自己的 lib
#   - socketdir 用 /tmp 避开当前目录权限问题
#
# 为什么以 root 启动再切用户：
#   Windows Docker Desktop 的 bind mount 顶层目录在容器内属主是 0:0，
#   而 PostgreSQL 要求数据目录属主 == 启动用户（postgres, uid 999），否则
#   pg_ctl 启动旧集群时报 "data directory has wrong ownership"。
#   这里用 root 把两个挂载点顶层 chown 给 postgres，再 su 到 postgres 执行。
#   chown 只改容器内 uid 映射，不影响宿主机 Windows 文件的属主。
# ============================================================
set -e

OLD_DATA=/old
NEW_DATA=/var/lib/postgresql/19/docker   # compose 挂载点 = 镜像 PGDATA = 宿主 postgresql/ 根

# ---- 阶段 0：root 修 bind mount 顶层属主，然后切换到 postgres 重跑主逻辑 ----
if [ "$(id -u)" = "0" ]; then
    echo "==> root: 修正 bind mount 顶层属主与权限"
    chown postgres:postgres "$OLD_DATA" "$NEW_DATA" 2>/dev/null || true
    # 递归修正源数据目录：新复制进来的目录内部文件可能是 0:0 或 197609 映射，
    # PostgreSQL 对数据目录内多个文件做属主检查，统一 chown 最稳妥（只读源，安全）。
    chown -R postgres:postgres "$OLD_DATA" 2>/dev/null || true
    # Windows bind mount 顶层强制 0777，PostgreSQL 要求数据目录 0700/0750，
    # pg_ctl 启动旧集群时会报 "data directory has invalid permissions"。
    chmod 700 "$OLD_DATA" 2>/dev/null || true
    chmod 700 "$NEW_DATA" 2>/dev/null || true
    # 旧集群 pg_hba 的 local 规则是 peer，pg_upgrade 强制走 Unix socket 且以业务
    # 用户连入，容器内系统用户 postgres 与业务用户不同名会被 peer 认证拒绝。
    # 这里只把 local all all 的 peer 改为 trust，host 的 scram 规则保持不变。
    OLD_HBA="$OLD_DATA/pg_hba.conf"
    if [ -f "$OLD_HBA" ]; then
        sed -i -E 's/^(local[[:space:]]+all[[:space:]]+all[[:space:]]+)peer([[:space:]]|$)/\1trust\2/' "$OLD_HBA"
        chown postgres:postgres "$OLD_HBA"
    fi
    exec su postgres -s /bin/sh -c "sh $0"
fi

# ---- 以下以 postgres 用户执行 ----
PGUSER="${PGUSER:?PGUSER 未设置}"
MODE="${PG_UPGRADE_MODE:-check}"

OLD_BIN=/usr/lib/postgresql/15/bin
NEW_BIN=/usr/lib/postgresql/19/bin

echo "==> pg_upgrade 模式: $MODE"
echo "==> 当前用户: $(id)"
echo "==> 旧集群二进制: $OLD_BIN (PG $($OLD_BIN/postgres --version))"
echo "==> 新集群二进制: $NEW_BIN (PG $($NEW_BIN/postgres --version))"
echo "==> 旧数据: $OLD_DATA (PG_VERSION=$(cat "$OLD_DATA/PG_VERSION" 2>/dev/null || echo MISSING))"

# 旧集群必须干净关闭：pg_upgrade 会因为 postmaster.pid 残留直接失败。
if [ -e "$OLD_DATA/postmaster.pid" ]; then
    echo "ERROR: 旧数据目录存在 postmaster.pid，源集群未干净关闭；请先停掉所有连源的容器/应用" >&2
    exit 1
fi

# 新集群数据目录就是挂载点 $NEW_DATA = /var/lib/postgresql/19/docker（宿主 postgresql/ 根）。
# initdb 到一个空的 NEW_DATA；若已初始化则复用。
if [ ! -f "$NEW_DATA/PG_VERSION" ]; then
    echo "==> initdb 新集群到 $NEW_DATA（--no-data-checksums, superuser=$PGUSER）"
    mkdir -p "$NEW_DATA"
    "$NEW_BIN/initdb" -D "$NEW_DATA" \
        --no-data-checksums \
        --username="$PGUSER" \
        --auth=trust
else
    echo "==> 新集群已存在 (PG_VERSION=$(cat "$NEW_DATA/PG_VERSION"))，跳过 initdb"
fi

# 公共参数。socketdir=/tmp 避免 pg_upgrade 在当前目录写 socket 的权限问题。
set -- \
    --old-bindir="$OLD_BIN" \
    --new-bindir="$NEW_BIN" \
    --old-datadir="$OLD_DATA" \
    --new-datadir="$NEW_DATA" \
    --username="$PGUSER" \
    --socketdir=/tmp \
    --no-sync

if [ "$MODE" = "check" ]; then
    echo "==> pg_upgrade --check（只读预检，不迁移数据）"
    set -- "$@" --check
elif [ "$MODE" = "run" ]; then
    echo "==> pg_upgrade 正式升级（--copy 复制数据文件，旧集群数据保留，需双份磁盘）"
    set -- "$@" --copy
else
    echo "ERROR: 未知 PG_UPGRADE_MODE=$MODE（应为 check 或 run）" >&2
    exit 1
fi

cd /tmp
"$NEW_BIN/pg_upgrade" "$@"

echo "==> pg_upgrade ($MODE) 完成"
if [ "$MODE" = "run" ]; then
    echo "==> 收尾（宿主侧按 README 步骤执行）："
    echo "    1) 统计未迁移：起 PG 19 后执行 migrate.sh stats（可重跑），等价命令："
    echo "       $NEW_BIN/vacuumdb -U $PGUSER --all --analyze-in-stages --missing-stats-only"
    echo "       $NEW_BIN/vacuumdb -U $PGUSER --all --analyze-only"
    echo "    2) 有 collation 版本警告时执行 REFRESH COLLATION VERSION"
    echo "    3) 不要执行 delete_old_cluster.sh：旧集群由宿主侧 cutover 删除，回退靠备份"
fi
