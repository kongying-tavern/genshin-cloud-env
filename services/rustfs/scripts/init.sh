#!/bin/sh
set -e

LOCK_FILE=/data/record/initialized.lock

if [ -f "$LOCK_FILE" ]; then
  echo "rustfs-init: already initialized"
  exit 0
fi

# rc 通过 RC_HOST_<alias> 读取连接信息，凭证须按 URI 编码。
ADMIN_AK=$(jq -rn --arg v "$RUSTFS_ADMIN_KEY" '$v | @uri')
ADMIN_SK=$(jq -rn --arg v "$RUSTFS_ADMIN_SECRET" '$v | @uri')
export RC_HOST_RUSTFS="http://${ADMIN_AK}:${ADMIN_SK}@rustfs:9000"

# 建桶并开启版本控制。
rc bucket create --ignore-existing "RUSTFS/$RUSTFS_BUCKET_IMAGE"
rc bucket version enable "RUSTFS/$RUSTFS_BUCKET_IMAGE"

# 匿名策略只开放读，写操作走鉴权服务账号。
rc bucket anonymous set download "RUSTFS/$RUSTFS_BUCKET_IMAGE"

# 同名服务账号先删后建，使重新初始化能应用最新凭证。
# 策略文件见 config/policy/uploadService.json。
rc admin service-account rm RUSTFS "$RUSTFS_SVC_KEY" >/dev/null 2>&1 || true
rc admin service-account create \
  --name "UploadSvc" \
  --description "Upload Service" \
  --policy /data/policy/uploadService.json \
  RUSTFS "$RUSTFS_SVC_KEY" "$RUSTFS_SVC_SECRET"

touch "$LOCK_FILE"
echo "rustfs-init: done"
