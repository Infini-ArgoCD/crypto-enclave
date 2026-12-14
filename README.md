# crypto-enclave

Nitro Enclaves 加密服务的节点侧组件（infini-staging 试点）。

## 架构总览

![整体架构](docs/architecture-overview.svg)

![证书关系](docs/certificate-relations.svg)

详细说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

### 构建链路

```
infini-service-crypto (tag)
  └─ crypto-build-eif
       ├─ go build -buildvcs=false
       ├─ buildah bud --timestamp 0 --isolation chroot --storage-driver vfs
       └─ nitro-cli build-enclave
            ├─ S3 crypto/crypto.eif
            └─ S3 crypto/manifest.json   (PCR0)

infini-enclave-launcher (tag)
  └─ crypto-enclave-launcher
       ├─ go build launcher main
       ├─ 从 S3 拉 latest crypto.eif
       ├─ podman build  (Dockerfile COPY main + crypto.eif → /app/)
       ├─ push ECR crypto-enclave:<tag>
       └─ bump 本仓库 overlays/staging 的 newTag
```

`buildah --timestamp 0` 是 PCR0 可复现的前提：`docker build` 的 layer 时间戳每次都变，
会导致 PCR0 漂移，使 KMS attested 策略失效。

### 运行链路

```
ArgoCD 同步本仓库
  ├─ DaemonSet vsock-proxy        → 节点出口 8000/8001/8002 → AWS 443
  ├─ DaemonSet enclave-launcher   → 每节点拉起 1 个 Enclave
  └─ DaemonSet device plugin      → 广告 aws.ec2.nitro/nitro_enclaves

enclave-launcher
  ├─ 连 Nacos 读 crypto-config（cpus / memory-mib / enclave 参数）
  ├─ nitro-cli run-enclave --eif-path /app/crypto.eif
  ├─ 经 vsock 50051 投递 bootstrap：加密配置 + identity.pem + identity.key.kms + 临时凭证
  ├─ 代理 Pod TCP 8080 ↔ vsock CID:50051
  └─ 注册 Nacos 实例 infini-crypto = grpcs://<podIP>:8080

Enclave 内（crypto 服务）
  ├─ 带 attestation 调 kms:Decrypt 解 identity 私钥（vsock-proxy 8000）
  │    KMS 策略校验 ImageSha384 / PCR0 / PCR3，不匹配直接 AccessDenied
  ├─ 用 identity 证书 + Roles Anywhere 换业务角色凭证（8002）
  ├─ 从 Secrets Manager 读业务密钥（8001）
  └─ 对外提供 mTLS gRPC：Encrypt / Decrypt / Sign / Generate
```

信任链的核心是 **PCR0 固定**：只有跑着这份 EIF 的 enclave 才能解开 identity 私钥，
只有拿到 identity 的 enclave 才能换取业务凭证。

## 分工

| 层 | 内容 | 管理方式 |
|---|---|---|
| 节点内核 | `nitro_enclaves` 模块、`/dev/nitro_enclaves` | EKS AMI 自带 |
| 节点资源 | allocator 预留 2 vCPU / 1024 MiB | [deploy/allocator-ssm.sh](deploy/allocator-ssm.sh) 经 SSM 一次性执行 |
| enclave 设备调度 | `aws.ec2.nitro/nitro_enclaves` 扩展资源 | `base/daemonset-nitro-device-plugin.yaml`（GitOps，AWS 官方公开镜像） |
| 节点出口 | vsock-proxy 8000/8001/8002 | `base/daemonset-vsock-proxy.yaml`（GitOps） |
| Enclave 生命周期 | `nitro-cli run-enclave` 监督、vsock bootstrap、Nacos 注册 | `base/daemonset-launcher.yaml`（GitOps，镜像 `crypto-enclave`） |
| 工具镜像 | nitro-cli + vsock-proxy | `tools/Dockerfile` → ECR `crypto-enclave-tools` |

allocator 之所以留在节点层：它要把 vCPU 和大页内存从宿主机上真实扣掉，容器无权替 kubelet 做这个资源裁决。

## 镜像

| 仓库 | 内容 | 构建方 |
|---|---|---|
| `crypto-enclave` | launcher 二进制 + `/app/crypto.eif` | `infini-enclave-launcher` 流水线（EIF 用 buildah `--timestamp 0` 可复现构建，PCR0 固定） |
| `crypto-enclave-tools` | nitro-cli + vsock-proxy | `tools/Jenkinsfile` |

EIF 烘在 launcher 镜像里（`/app/crypto.eif`，与二进制内硬编码路径一致），不再通过 hostPath 分发。

## 运行时依赖

launcher 启动前以下对象必须存在，否则 Pod 无法就绪：

| 对象 | 类型 | 键/内容 |
|---|---|---|
| `nacos-client` | ConfigMap（GitOps） | `NACOS_SERVER_ADDR`、`NACOS_NAMESPACE_ID`、`NACOS_GROUP` |
| `nacos-client-auth` | Secret（手工） | `NACOS_USERNAME`、`NACOS_PASSWORD` |
| `crypto-bootstrap-identity` | Secret（手工） | `identity.pem`、`identity.key.kms`（团队制备） |
| Nacos 配置 | 配置中心 | data-id `crypto-config`，group `DEFAULT_GROUP` |

`crypto-config` 结构：

```json
{
  "cpus": 2,
  "memory-mib": 768,
  "enclave": {
    "region": "ap-east-1",
    "secret-id": "<业务 Secrets Manager secret id>",
    "role-arn": "<Roles Anywhere 运行角色 ARN>",
    "profile-arn": "<Roles Anywhere profile ARN>",
    "trust-anchor-arn": "<Roles Anywhere trust anchor ARN>",
    "identity-kms-key-id": "<identity 密钥 KMS key ARN>"
  }
}
```

## 调度约束

工作负载 DaemonSet（launcher / vsock-proxy）限定在专用节点组上：

- `nodeSelector: role=crypto-enclave`
- `toleration: infini.io/crypto=enclave:NoSchedule`

device plugin 用另一个标签，只管它自己在哪些节点启动：

- `nodeSelector: aws-nitro-enclaves-k8s-dp=enabled`

节点组由 launch template `infini-staging-crypto-enclave` 创建（`EnclaveOptions: Enabled`、`m7i.xlarge`）。
注意：`m7i-flex` 不支持 Nitro Enclaves，不能用 flex 机型。

## 落地顺序

1. 节点组 ACTIVE，并打标签：
   `role=crypto-enclave`、`infini.io/crypto=enclave:NoSchedule`（taint）、`aws-nitro-enclaves-k8s-dp=enabled`；
2. SSM 执行 `deploy/allocator-ssm.sh`；
3. 构建并推送 `crypto-enclave`（含 EIF）与 `crypto-enclave-tools` 镜像；
4. 创建 `nacos-client-auth`、`crypto-bootstrap-identity` Secret，写入 Nacos `crypto-config`；
5. ArgoCD 同步 `overlays/staging`（含 device plugin）；
6. 验证：节点 allocatable 出现 `aws.ec2.nitro/nitro_enclaves: 4`、launcher Pod 就绪、
   `nitro-cli describe-enclaves` 为 RUNNING、Nacos 出现 `infini-crypto` 实例。
