#!/bin/sh
set -eu

# 补齐远程访问规则：官方 entrypoint 只在空数据目录 initdb 时追加，
# 已有数据目录存在 PG_VERSION 时官方跳过该步，容器外连不上。
# 在 postmaster 启动前幂等补齐，规则随启动生效，无需 reload。
PGDATA="${PGDATA:-/var/lib/postgresql/19/docker}"
HBA="$PGDATA/pg_hba.conf"

if [ -f "$PGDATA/PG_VERSION" ] && \
   ! grep -qE '^host[[:space:]]+all[[:space:]]+all[[:space:]]+all([[:space:]]|$)' "$HBA" 2>/dev/null; then
    printf '\nhost all all all scram-sha-256\n' >> "$HBA"
    echo "pg-entrypoint: 已补齐 pg_hba 远程访问规则"
fi

exec docker-entrypoint.sh "$@"
