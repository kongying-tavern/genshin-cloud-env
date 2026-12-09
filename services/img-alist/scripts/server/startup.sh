#!/usr/bin/env bash

ALIST=/opt/alist/alist
ALIST_DIR=/opt/alist

chown -R ${PUID}:${PGID} "${ALIST_DIR}"
umask ${UMASK}

# 临时关闭历史记录，避免口令落进 history
set +o history

# 设置管理员口令
$ALIST admin set "${ADMIN_PASSWORD}"
# 取消管理员的两步验证
$ALIST cancel2fa

set -o history

exec su-exec ${PUID}:${PGID} ${ALIST} server --no-prefix "${ALIST_DIR}"
