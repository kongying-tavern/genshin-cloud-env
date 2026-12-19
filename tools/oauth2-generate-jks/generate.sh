#!/usr/bin/env bash
set -euo pipefail

# 生成 OAuth2 JWT 密钥库（PKCS12 格式，文件名沿用 .jks）。
# 用本地 openssl 签自签名证书再导出，无需 JDK 或容器。
# 口令与输出路径默认读根目录 .env，也可用选项覆盖。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"

OUTPUT=""
PASSWORD=""
ALIAS="oauth2"
VALIDITY="3650"
KEYSIZE="2048"
DNAME="CN=genshin-map-oauth2, O=kongying-tavern, C=CN"

usage() {
  cat <<'EOF'
用法: generate.sh <--generate> [选项]
      generate.sh --help

用本地 openssl 生成 OAuth2 JWT 密钥库（PKCS12，文件名沿用 .jks）。
不带参数或 --help 显示本说明。

动作:
  --generate          执行生成（必须显式指定）

选项:
  -o, --output <path>     输出文件，默认 <DATA_DIR>/api/secrets/oauth2.jks
  -p, --password <pass>   密钥库口令，默认读 .env 的 OAUTH2_JKS_PASSWORD
  -a, --alias <alias>     密钥别名，默认 oauth2
  -v, --validity <days>   有效期天数，默认 3650
  -k, --keysize <bits>    RSA 位数，默认 2048
  -d, --dname <dn>        DN，默认 CN=genshin-map-oauth2, O=kongying-tavern, C=CN
      --env-file <path>  指定 .env（默认 <项目根>/.env）
  -h, --help              显示本说明

说明:
  必须显式传 --generate 才会生成，避免误运行。
  口令与 DATA_DIR 从 .env 读取，命令行不出现口令。
  目标文件已存在时拒绝覆盖，请先手动移走。
  生成在临时目录完成，成功后落到目标路径；失败不留半成品。
EOF
}

need_value() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "参数 $1 缺少取值" >&2
        exit 2
    fi
}

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

if [ "$#" -eq 0 ]; then
    usage
    exit 0
fi

GENERATE=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --generate)     GENERATE=1; shift ;;
        -o|--output)    need_value "$@"; OUTPUT="$2"; shift 2 ;;
        -p|--password)  need_value "$@"; PASSWORD="$2"; shift 2 ;;
        -a|--alias)     need_value "$@"; ALIAS="$2"; shift 2 ;;
        -v|--validity)  need_value "$@"; VALIDITY="$2"; shift 2 ;;
        -k|--keysize)   need_value "$@"; KEYSIZE="$2"; shift 2 ;;
        -d|--dname)     need_value "$@"; DNAME="$2"; shift 2 ;;
        --env-file)     need_value "$@"; ENV_FILE="$2"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [ "$GENERATE" -ne 1 ]; then
    echo "ERROR: 必须显式传 --generate 才会生成" >&2
    usage >&2
    exit 2
fi

case "$VALIDITY" in ''|*[!0-9]*) die "--validity 必须是正整数: $VALIDITY" ;; esac
case "$KEYSIZE"  in ''|*[!0-9]*) die "--keysize 必须是正整数: $KEYSIZE" ;; esac
[ "$VALIDITY" -gt 0 ] || die "--validity 必须是正整数: $VALIDITY"
[ "$KEYSIZE"  -gt 0 ] || die "--keysize 必须是正整数: $KEYSIZE"

env_get() {
    local key="$1" val
    val=$(grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d '\r') || true
    printf '%s' "$val"
}

# 宿主侧路径：Windows 反斜杠 / 盘符 -> POSIX，供 shell 文件操作使用。
# .env 里双反斜杠是转义写法，先收敛成单反斜杠，再统一成斜杠。
to_posix_path() {
    local p="$1"
    p="${p//\\\\/\\}"
    p="${p//\\//}"
    while [[ "$p" == *//* ]]; do p="${p//\/\//}"; done
    p="${p%/}"
    if [[ "$p" =~ ^([A-Za-z]):/(.*)$ ]]; then
        p="/$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')/${BASH_REMATCH[2]}"
    fi
    printf '%s' "$p"
}

# openssl 参数路径：统一转成 Windows 正斜杠格式（Git Bash 下 MSYS 不转换）。
to_openssl_path() {
    local p="$1"
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$p"
    else
        printf '%s' "$p"
    fi
}

# keytool 风格 DN（逗号分隔）转 openssl subj（斜杠分隔，每项以 / 开头）。
to_subj() {
    local dn="$1" item subj=""
    dn="${dn#,}"
    local IFS=','
    for item in $dn; do
        item="$(printf '%s' "$item" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        [ -n "$item" ] && subj="$subj/$item"
    done
    printf '%s' "$subj"
}

[ -f "$ENV_FILE" ] || die "env 文件不存在: $ENV_FILE"
command -v openssl >/dev/null 2>&1 || die "找不到 openssl，请先安装"

if [ -z "$PASSWORD" ]; then
    PASSWORD="$(env_get OAUTH2_JKS_PASSWORD)"
fi
[ -n "$PASSWORD" ] || die "缺少口令：在 .env 设置 OAUTH2_JKS_PASSWORD，或传 -p <口令>"

if [ -z "$OUTPUT" ]; then
    DATA_DIR_RAW="$(env_get DATA_DIR)"
    [ -n "$DATA_DIR_RAW" ] || die "env 缺 DATA_DIR"
    OUTPUT="$(to_posix_path "$DATA_DIR_RAW")/api/secrets/oauth2.jks"
fi

OUTPUT="$(to_posix_path "$OUTPUT")"
OUT_DIR="$(dirname "$OUTPUT")"
[ -e "$OUTPUT" ] && die "输出文件已存在，拒绝覆盖: $OUTPUT"

# 口令经环境变量传给 openssl，不进命令行。
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
KEY_OPENSSL="$(to_openssl_path "$TMP_DIR/key.pem")"
CERT_OPENSSL="$(to_openssl_path "$TMP_DIR/cert.pem")"
JKS_OPENSSL="$(to_openssl_path "$TMP_DIR/oauth2.jks")"

SUBJ="$(to_subj "$DNAME")"
[ -n "$SUBJ" ] || die "DN 无效: $DNAME"

log "生成自签名证书（RSA $KEYSIZE，有效期 $VALIDITY 天）"
export JKS_PASS="$PASSWORD"
# -subj 以 / 开头会被 Git Bash 改写，用 MSYS2_ARG_CONV_EXCL 排除转换。
MSYS2_ARG_CONV_EXCL='*' openssl req -x509 -newkey "rsa:$KEYSIZE" \
    -keyout "$KEY_OPENSSL" -out "$CERT_OPENSSL" \
    -days "$VALIDITY" -passout env:JKS_PASS -subj "$SUBJ" >/dev/null 2>&1 \
    || die "openssl 生成证书失败"

log "导出 PKCS12 密钥库（alias=$ALIAS）"
MSYS2_ARG_CONV_EXCL='*' openssl pkcs12 -export \
    -inkey "$KEY_OPENSSL" -in "$CERT_OPENSSL" \
    -name "$ALIAS" -out "$JKS_OPENSSL" \
    -passin env:JKS_PASS -passout env:JKS_PASS >/dev/null 2>&1 \
    || die "openssl 导出密钥库失败"

mkdir -p "$OUT_DIR"
cp "$TMP_DIR/oauth2.jks" "$OUTPUT"
chmod 600 "$OUTPUT" 2>/dev/null || true

log "密钥库已生成: $OUTPUT"
echo "请妥善保存口令，确保 .env 的 OAUTH2_JKS_PASSWORD 与之相同，且不要提交 .env。"
