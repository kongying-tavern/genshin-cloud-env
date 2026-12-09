#!/usr/bin/env bash

MC=/usr/bin/mc

# 设置 MinIO 客户端别名
set +o history
$MC alias set minio http://localhost:9000 "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}"
set -o history

# 健康检查
$MC ping minio --count 5 || exit 1

exit 0;
