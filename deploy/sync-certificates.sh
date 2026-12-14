#!/bin/sh
# 同步 cert-manager 签发的 crypto 证书到 enclave 实际读取的两处：
#   1) Secrets Manager 业务 Secret 的 tls.app.crt / tls.app.key（mTLS server 证书）
#   2) K8s Secret crypto-bootstrap-identity 的 identity.pem / identity.key.kms（Roles Anywhere）
#
# 用法：
#   sync-certificates.sh                 # 两处都同步
#   sync-certificates.sh --server        # 只同步 mTLS server 证书
#   sync-certificates.sh --identity      # 只同步 identity 证书
#   sync-certificates.sh --all --dry-run # 只检查不写入
#
# 依赖：kubectl、awscli v2、openssl、python3
# 权限：K8s 读 crypto-enclave-identity / 写 crypto-bootstrap-identity / patch launcher DaemonSet；
#      AWS secretsmanager:GetSecretValue+PutSecretValue、kms:Encrypt（两个 key）
set -eu

NAMESPACE="${NAMESPACE:-crypto-enclave}"
SRC_SECRET="${SRC_SECRET:-crypto-enclave-identity}"
BOOTSTRAP_SECRET="${BOOTSTRAP_SECRET:-crypto-bootstrap-identity}"
AWS_SECRET_ID="${AWS_SECRET_ID:-infini/test/crypto}"
IDENTITY_KMS_KEY="${IDENTITY_KMS_KEY:-arn:aws:kms:ap-east-1:400534945462:key/eb9ebdd6-4479-44ca-9d96-aa2fa8c5a832}"
REGION="${REGION:-ap-east-1}"
LAUNCHER_DS="${LAUNCHER_DS:-enclave-launcher}"
DRY_RUN="${DRY_RUN:-0}"

DO_SERVER=1
DO_IDENTITY=1

for arg in "$@"; do
  case "$arg" in
    --server)   DO_IDENTITY=0 ;;
    --identity) DO_SERVER=0 ;;
    --all)      DO_SERVER=1; DO_IDENTITY=1 ;;
    --dry-run)  DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,17p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

fingerprint() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/^.*=//'
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# ---------- 1. 取源证书 ----------
log "reading source secret ${NAMESPACE}/${SRC_SECRET}"
kubectl get secret "$SRC_SECRET" -n "$NAMESPACE" \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > "$WORKDIR/src.crt"
kubectl get secret "$SRC_SECRET" -n "$NAMESPACE" \
  -o jsonpath='{.data.tls\.key}' | base64 -d > "$WORKDIR/src.key"

CERT_PUB=$(openssl x509 -in "$WORKDIR/src.crt" -pubkey -noout | openssl md5)
KEY_PUB=$(openssl pkey -in "$WORKDIR/src.key" -pubout | openssl md5)
if [ "$CERT_PUB" != "$KEY_PUB" ]; then
  echo "ERROR: source certificate and private key do not match" >&2
  exit 1
fi

SRC_FP=$(fingerprint "$WORKDIR/src.crt")
log "source fingerprint: $SRC_FP"

# 统一转 PKCS#8 DER，供 KMS 加密
openssl pkcs8 -topk8 -nocrypt -in "$WORKDIR/src.key" \
  -outform DER -out "$WORKDIR/src.key.der"

CHANGED=0

# ---------- 2. 同步 mTLS server 证书到 Secrets Manager ----------
if [ "$DO_SERVER" = 1 ]; then
  log "checking server certificate in Secrets Manager: ${AWS_SECRET_ID}"
  aws secretsmanager get-secret-value \
    --secret-id "$AWS_SECRET_ID" \
    --region "$REGION" \
    --query SecretString --output text > "$WORKDIR/secret.json"

  python3 - "$WORKDIR/secret.json" "$WORKDIR/cur.crt" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
open(sys.argv[2], "w").write(o["tls"]["app.crt"])
PY

  CUR_FP=$(fingerprint "$WORKDIR/cur.crt")
  if [ "$CUR_FP" = "$SRC_FP" ]; then
    log "server certificate already up to date"
  else
    BIZ_KEY=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["kms-key-id"])' "$WORKDIR/secret.json")
    log "encrypting private key with business KMS key: $BIZ_KEY"
    aws kms encrypt \
      --key-id "$BIZ_KEY" \
      --plaintext "fileb://$WORKDIR/src.key.der" \
      --region "$REGION" \
      --query CiphertextBlob --output text | tr -d '\n' > "$WORKDIR/app.key.b64"

    python3 - "$WORKDIR/secret.json" "$WORKDIR/src.crt" "$WORKDIR/app.key.b64" "$WORKDIR/secret.new.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
o["tls"]["app.crt"] = open(sys.argv[2]).read()
o["tls"]["app.key"] = open(sys.argv[3]).read().strip()
json.dump(o, open(sys.argv[4], "w"))
PY

    if [ "$DRY_RUN" = 1 ]; then
      log "[dry-run] would update Secrets Manager ${AWS_SECRET_ID} (app.crt + app.key)"
    else
      aws secretsmanager put-secret-value \
        --secret-id "$AWS_SECRET_ID" \
        --region "$REGION" \
        --secret-string "file://$WORKDIR/secret.new.json" > /dev/null
      log "Secrets Manager updated"
      CHANGED=1
    fi
  fi
fi

# ---------- 3. 同步 identity 证书到 bootstrap Secret ----------
if [ "$DO_IDENTITY" = 1 ]; then
  log "checking identity certificate in secret ${NAMESPACE}/${BOOTSTRAP_SECRET}"
  if kubectl get secret "$BOOTSTRAP_SECRET" -n "$NAMESPACE" \
       -o jsonpath='{.data.identity\.pem}' 2>/dev/null | base64 -d > "$WORKDIR/cur.identity.pem" 2>/dev/null; then
    CUR_ID_FP=$(fingerprint "$WORKDIR/cur.identity.pem" 2>/dev/null || true)
  else
    CUR_ID_FP=""
  fi

  if [ "$CUR_ID_FP" = "$SRC_FP" ]; then
    log "identity certificate already up to date"
  else
    log "encrypting identity key with KMS key: ${IDENTITY_KMS_KEY}"
    aws kms encrypt \
      --key-id "$IDENTITY_KMS_KEY" \
      --plaintext "fileb://$WORKDIR/src.key.der" \
      --region "$REGION" \
      --query CiphertextBlob --output text | base64 -d > "$WORKDIR/identity.key.kms"

    if [ "$DRY_RUN" = 1 ]; then
      log "[dry-run] would update secret ${NAMESPACE}/${BOOTSTRAP_SECRET}"
    else
      kubectl create secret generic "$BOOTSTRAP_SECRET" -n "$NAMESPACE" \
        --from-file=identity.pem="$WORKDIR/src.crt" \
        --from-file=identity.key.kms="$WORKDIR/identity.key.kms" \
        --dry-run=client -o yaml | kubectl apply -f - > /dev/null
      log "bootstrap secret updated"
      CHANGED=1
    fi
  fi
fi

# ---------- 4. 有变更则滚动重启 launcher ----------
if [ "$CHANGED" = 1 ]; then
  log "rolling restart daemonset ${NAMESPACE}/${LAUNCHER_DS}"
  kubectl rollout restart daemonset "$LAUNCHER_DS" -n "$NAMESPACE"
else
  log "no change detected; skip restart"
fi

log "done"
