#!/usr/bin/env bash

set -e

BASE_DIR=/data
DATA_DIR=${BASE_DIR}/record
LOCK_FILE=${DATA_DIR}/initialized.lock

# 初始化步骤
function step_init_minio () {
  mc alias set minio http://minio:9000 "${MINIO_ROOT_USERNAME}" "${MINIO_ROOT_PASSWORD}"

  # 仅重建同名 access key 的 service account，不动其他账号
  if mc admin user svcacct info minio "${MINIO_KEY}" >/dev/null 2>&1; then
    mc admin user svcacct rm minio "${MINIO_KEY}"
  fi
  mc admin user svcacct add \
    --access-key "${MINIO_KEY}" \
    --secret-key "${MINIO_SECRET}" \
    --policy /data/policy/uploadService.json \
    --name "UploadSvc" \
    --description "Upload Service" \
    minio "${MINIO_ROOT_USERNAME}"
}

function step_add_img2webp_trigger () {
  mc admin config set minio \
    notify_redis:1 \
    address="redis:6379" \
    format="access" \
    key="MINIO_BUCKET_NOTIFY:IMAGE" \
    password="" \
    queue_dir="" \
    queue_limit="0"
  mc admin service restart minio
  mc mb \
    --ignore-existing \
    --region "minio" \
    --with-versioning \
    minio/${MINIO_BUCKET_IMAGE}
  mc version enable minio/${MINIO_BUCKET_IMAGE}
  # 桶策略只影响匿名访问，不影响 service account 的 IAM 策略
  # 所有读为匿名 GET/HEAD，写操作走鉴权的 service account
  mc anonymous set download minio/${MINIO_BUCKET_IMAGE}

  # 仅清除同名 ARN 下的事件规则，再加回四条
  if mc event ls minio/${MINIO_BUCKET_IMAGE} 2>/dev/null | grep "arn:minio:sqs::1:redis" >/dev/null; then
    mc event rm minio/${MINIO_BUCKET_IMAGE} arn:minio:sqs::1:redis --event ''
  fi
  mc event add minio/${MINIO_BUCKET_IMAGE} arn:minio:sqs::1:redis --suffix .jpg --event put
  mc event add minio/${MINIO_BUCKET_IMAGE} arn:minio:sqs::1:redis --suffix .jpeg --event put
  mc event add minio/${MINIO_BUCKET_IMAGE} arn:minio:sqs::1:redis --suffix .jfif --event put
  mc event add minio/${MINIO_BUCKET_IMAGE} arn:minio:sqs::1:redis --suffix .png --event put
}

# 主流程
function turn_off_history () {
  set +o history
}

function turn_on_history () {
  set -o history
}

function do_initialize () {
  step_init_minio
  step_add_img2webp_trigger
}

function post_initialize () {
  touch "${LOCK_FILE}"
}

# 执行入口
if [ ! -f "$LOCK_FILE" ]; then
  turn_off_history
  do_initialize
  turn_on_history

  post_initialize
fi
