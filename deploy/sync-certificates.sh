#!/bin/sh
# 在受信任的工作站手动更新 Roles Anywhere 身份。仅处理启动身份，不访问业务 Secret。
# 用法：sync-certificates.sh --identity [--dry-run]
set -eu
umask 077

NAMESPACE="${NAMESPACE:-crypto-enclave}"
SRC_SECRET="${SRC_SECRET:-crypto-enclave-identity}"
BOOTSTRAP_SECRET="${BOOTSTRAP_SECRET:-crypto-bootstrap-identity}"
IDENTITY_KMS_KEY="${IDENTITY_KMS_KEY:-arn:aws:kms:ap-east-1:400534945462:key/eb9ebdd6-4479-44ca-9d96-aa2fa8c5a832}"
REGION="${REGION:-ap-east-1}"
LAUNCHER_DS="${LAUNCHER_DS:-enclave-launcher}"
DRY_RUN="${DRY_RUN:-0}"

for arg in "$@"; do
  case "$arg" in
    --identity) ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

fingerprint() {
  openssl x509 -in "$1" -noout -fingerprint -sha256
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

log "checking Roles Anywhere identity"
kubectl get secret "$SRC_SECRET" -n "$NAMESPACE" \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > "$WORKDIR/src.crt"
SRC_FP=$(fingerprint "$WORKDIR/src.crt")

kubectl get secret "$BOOTSTRAP_SECRET" -n "$NAMESPACE" --ignore-not-found \
  -o jsonpath='{.data.identity\.pem}' > "$WORKDIR/current.b64"
if [ -s "$WORKDIR/current.b64" ]; then
  base64 -d < "$WORKDIR/current.b64" > "$WORKDIR/current.pem"
  CURRENT_FP=$(fingerprint "$WORKDIR/current.pem")
  if [ "$CURRENT_FP" = "$SRC_FP" ]; then
    log "identity certificate already up to date"
    exit 0
  fi
fi

if [ "$DRY_RUN" = 1 ]; then
  log "[dry-run] identity update required"
  exit 0
fi

# 只在确需更换时读取私钥，核对公钥，防止签发期间两次读取的版本不一致。
kubectl get secret "$SRC_SECRET" -n "$NAMESPACE" \
  -o jsonpath='{.data.tls\.key}' | base64 -d > "$WORKDIR/src.key"
openssl x509 -in "$WORKDIR/src.crt" -pubkey -noout > "$WORKDIR/cert.pub"
openssl pkey -in "$WORKDIR/src.key" -pubout > "$WORKDIR/key.pub"
if ! cmp -s "$WORKDIR/cert.pub" "$WORKDIR/key.pub"; then
  echo "identity certificate and private key do not match" >&2
  exit 1
fi

openssl pkcs8 -topk8 -nocrypt -in "$WORKDIR/src.key" \
  -outform DER -out "$WORKDIR/src.key.der"
aws kms encrypt --key-id "$IDENTITY_KMS_KEY" --region "$REGION" \
  --plaintext "fileb://$WORKDIR/src.key.der" \
  --query CiphertextBlob --output text > "$WORKDIR/wrapped.b64"
base64 -d < "$WORKDIR/wrapped.b64" > "$WORKDIR/identity.key.kms"
test -s "$WORKDIR/identity.key.kms"

kubectl create secret generic "$BOOTSTRAP_SECRET" -n "$NAMESPACE" \
  --from-file=identity.pem="$WORKDIR/src.crt" \
  --from-file=identity.key.kms="$WORKDIR/identity.key.kms" \
  --dry-run=client -o yaml | kubectl apply -f - > /dev/null
kubectl rollout restart daemonset "$LAUNCHER_DS" -n "$NAMESPACE"
