# 证书同步（sync-certificates）

cert-manager 只维护 Secret `crypto-enclave-identity`，但 enclave 实际读取的是另外两处，
且私钥需要先经 KMS 加密、再按特定编码写入。本目录的脚本与 CronJob 负责这层“胶水”。

## 同步目标

| 目标 | 键 | 私钥加密 key | 编码 |
|---|---|---|---|
| Secrets Manager `infini/test/crypto` | `tls.app.crt` / `tls.app.key` | 业务 key（Secret 里的 `kms-key-id`） | base64 |
| K8s Secret `crypto-bootstrap-identity` | `identity.pem` / `identity.key.kms` | 启动 key `eb9ebdd6…` | 原始二进制 |

源证书：Secret `crypto-enclave` 命名空间下的 `crypto-enclave-identity`（cert-manager 产出）。
当前 identity 与 mTLS server 共用同一张证书；脚本按指纹比对，两处都对齐到源证书。

## 文件

| 文件 | 作用 |
|---|---|
| `deploy/sync-certificates.sh` | 同步脚本，可本地执行，也可作为 CronJob 入口 |
| `tools/Dockerfile.cert-sync` | 运行脚本的最小镜像（kubectl + awscli + openssl + python3） |
| `base/rbac-cert-sync.yaml` | ServiceAccount（IRSA）+ Role + RoleBinding |
| `base/cronjob-cert-sync.yaml` | 每小时自动同步的 CronJob |

## 前置条件

### 1. 构建并推送镜像

```bash
docker build -f tools/Dockerfile.cert-sync -t crypto-enclave-cert-sync:v1 .
aws ecr get-login-password --region ap-east-1 \
  | docker login --username AWS --password-stdin 400534945462.dkr.ecr.ap-east-1.amazonaws.com
docker tag crypto-enclave-cert-sync:v1 \
  400534945462.dkr.ecr.ap-east-1.amazonaws.com/crypto-enclave-cert-sync:v1
docker push 400534945462.dkr.ecr.ap-east-1.amazonaws.com/crypto-enclave-cert-sync:v1
```

### 2. 创建 IRSA 角色

ServiceAccount `crypto-enclave/cert-sync` 绑定角色 `crypto-enclave-cert-sync`。
信任策略需指向集群 OIDC provider，条件限定该 ServiceAccount：

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::400534945462:oidc-provider/oidc.eks.ap-east-1.amazonaws.com/id/<OIDC_ID>" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "oidc.eks.ap-east-1.amazonaws.com/id/<OIDC_ID>:sub": "system:serviceaccount:crypto-enclave:cert-sync"
      }
    }
  }]
}
```

角色权限策略：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["secretsmanager:GetSecretValue", "secretsmanager:PutSecretValue", "secretsmanager:DescribeSecret"],
      "Resource": "arn:aws:secretsmanager:ap-east-1:400534945462:secret:infini/test/crypto-*"
    },
    {
      "Effect": "Allow",
      "Action": ["kms:Encrypt", "kms:DescribeKey"],
      "Resource": [
        "arn:aws:kms:ap-east-1:400534945462:key/eb9ebdd6-4479-44ca-9d96-aa2fa8c5a832",
        "arn:aws:kms:ap-east-1:400534945462:key/727a889f-1f1f-462f-b853-21fab2c1dd8a"
      ]
    }
  ]
}
```

### 3. 在两个 KMS key 的 key policy 中放行该角色

KMS key policy 默认只允许 root 和 enclave 角色。需要为每个 key 追加一段：

```json
{
  "Sid": "Allow cert-sync role to encrypt during rotation",
  "Effect": "Allow",
  "Principal": { "AWS": "arn:aws:iam::400534945462:role/crypto-enclave-cert-sync" },
  "Action": ["kms:Encrypt", "kms:DescribeKey"],
  "Resource": "*"
}
```

涉及两个 key：

- 启动 key `eb9ebdd6-4479-44ca-9d96-aa2fa8c5a832`
- 业务 key `727a889f-1f1f-462f-b853-21fab2c1dd8a`（以 Secret 中 `kms-key-id` 为准）

## 运行方式

### 自动（CronJob）

`crypto-cert-sync` 每小时第 17 分钟运行一次。脚本先比对指纹：

- 一致 → 输出 `already up to date`，不写、不重启；
- 不一致 → 加密私钥、更新目标、`rollout restart` launcher。

### 手动

```bash
# 立即跑一次完整同步
kubectl create job --from=cronjob/crypto-cert-sync cert-sync-manual-$(date +%s) -n crypto-enclave

# 只检查、不写入（本地执行）
./deploy/sync-certificates.sh --all --dry-run

# 只同步服务证书 / 只同步 identity
./deploy/sync-certificates.sh --server
./deploy/sync-certificates.sh --identity
```

本地执行需要本机已配置可用的 kubectl context 与 AWS 凭证（且凭证有上述权限）。

## 脚本行为

1. 读取 `crypto-enclave-identity` 的 `tls.crt` / `tls.key`，校验公私钥配对；
2. 计算源证书 SHA-256 指纹；
3. 私钥转 PKCS#8 DER；
4. 与 Secrets Manager 的 `tls.app.crt` 比指纹，不一致则用业务 key 加密并更新（保留 `kms-key-id` / `ca.crt` / `callers` / `keys`）；
5. 与 bootstrap Secret 的 `identity.pem` 比指纹，不一致则用启动 key 加密并更新；
6. 任一处有变更才 `rollout restart` launcher；
7. 退出码：0 成功；非 0 表示读取、加密或写入失败。

## 排障

| 现象 | 排查 |
|---|---|
| `AccessDenied` on kms:Encrypt | IRSA 角色未生效，或 key policy 未放行 cert-sync 角色 |
| `AccessDenied` on secretsmanager:PutSecretValue | 角色策略缺少 PutSecretValue，或 Secret 名字与 ARN 不匹配 |
| 同步后 enclave 启动失败 | 检查编码：`identity.key.kms` 必须是原始二进制，`app.key` 必须是 base64；再校验私钥与证书配对 |
| 仓库里 `--dry-run` 正常但 CronJob 不写 | 检查 ServiceAccount 注解里的 role ARN 是否存在，`kubectl describe sa cert-sync -n crypto-enclave` |
