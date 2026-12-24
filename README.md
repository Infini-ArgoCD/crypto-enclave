# crypto-enclave

Nitro Enclaves 加密服务的节点侧组件。请只渲染环境目录，base 不含完整的环境参数。

| 环境 | ArgoCD 路径 | 集群 | 额外 Nacos 注册 |
| --- | --- | --- | --- |
| test | `overlays/test` | infini-staging | sandbox |
| prod | `overlays/prod` | infini-prod | 无 |

每个环境的 `environment.yaml` 设置企业空间、IRSA 角色和证书签发器，base 使用 `crypto-launcher` 和 `crypto-runtime` 作为镜像名，各环境的 `kustomization.yaml` 用 `newName` 指定 ECR 仓库，用 `newTag` 分别管理版本。两个集群分别提供 `crypto-nacos` 和 `crypto-bootstrap-identity` Secret。主 namespace 由各自的 `APP_ENV` 指定。

迁移时同步更新测试 Application 的 source.path 和流水线写入路径。同步前检查旧 ConfigMap `nacos-client` 是否存在仓库外的使用方。首次同步前确认目标仓库已发布对应的 launcher 和 runtime 标签，核对 ECR、生产 IRSA 角色与信任策略、ClusterIssuer、节点和身份材料。

### 构建链路

工具流水线使用 `tools/Jenkinsfile`，固定从 `main` 拉取。选择 ENV（test 或 prod）和 TARGET（builder 或 runtime），TAG 填不含前缀的版本。四种制品共用 `<env>/infini-service-crypto`，分别使用 builder-、runtime-、eif- 和 launcher- 前缀。builder 只推送 ECR。runtime 推送成功后，流水线使用 infini-argo 将目标环境 crypto-runtime 的 newTag 提交到 main。实际部署由 ArgoCD 的同步策略决定。Jenkins 的 go 模板负责编译，附加的工具容器负责构建、发布和校验 EIF。只有构建 EIF 的工具容器需要特权模式。节点上的 vsock-proxy 使用独立的 runtime 目标，不随 builder 发布。

```
infini-service-crypto (tag)
  └─ crypto-build-eif
       ├─ go build -buildvcs=false
       ├─ buildah bud --timestamp 0 --isolation chroot --storage-driver vfs
       └─ nitro-cli build-enclave
            └─ ORAS → ECR <env>/infini-service-crypto:eif-<tag> (crypto.eif + manifest.json)

infini-enclave-launcher (tag)
  └─ crypto-enclave-launcher
       ├─ go build launcher main
       ├─ 按 EIF_TAG 解析 OCI digest，拉取 crypto.eif 并核对 SHA-256、PCR0
       ├─ podman build  (Dockerfile COPY main + crypto.eif → /app/)
       ├─ push ECR <env>/infini-service-crypto:launcher-<tag>
       └─ bump 本仓库 overlays/<env> 的 newTag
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
  ├─ 用独立 vsock 通道接收 CSR，通过 cert-manager 申请并返回服务证书
  ├─ 代理 Pod TCP 8080 ↔ vsock CID:50051
  └─ 注册 Nacos 实例 infini-crypto = grpcs://<podIP>:8080

Enclave 内（crypto 服务）
  ├─ 带 attestation 调 kms:Decrypt 解 identity 私钥（vsock-proxy 8000）
  │    KMS 策略校验 ImageSha384 / PCR0 / PCR3，不匹配直接 AccessDenied
  ├─ 用 identity 证书 + Roles Anywhere 换业务角色凭证（8002）
  ├─ 从 Secrets Manager 读业务密钥（8001）
  ├─ 在内存生成服务私钥，申请并校验服务证书，后台续期
  └─ 对外提供 mTLS gRPC：Encrypt / Decrypt / Sign / Generate
```

KMS 对启动身份解封校验镜像和父机角色度量。cert-manager 自动审批使用 Kubernetes 身份，不校验 Nitro 证明。

## 分工

| 层 | 内容 | 管理方式 |
|---|---|---|
| 节点内核 | `nitro_enclaves` 模块、`/dev/nitro_enclaves` | EKS AMI 自带 |
| 节点资源 | allocator 预留 2 vCPU / 1024 MiB | [deploy/allocator-ssm.sh](deploy/allocator-ssm.sh) 经 SSM 一次性执行 |
| enclave 设备调度 | `aws.ec2.nitro/nitro_enclaves` 扩展资源 | `base/resources.yaml`（GitOps，AWS 官方公开镜像） |
| 节点出口 | vsock-proxy 8000/8001/8002 | `base/resources.yaml`（GitOps） |
| Enclave 生命周期 | `nitro-cli run-enclave` 监督、vsock bootstrap、Nacos 注册 | `base/resources.yaml`（GitOps，镜像 `crypto-enclave`） |
| 工具镜像 | Amazon Linux Minimal + vsock-proxy + procps-ng | `tools/Dockerfile` → ECR `<env>/infini-service-crypto:runtime-<tag>` |

allocator 之所以留在节点层：它要把 vCPU 和大页内存从宿主机上真实扣掉，容器无权替 kubelet 做这个资源裁决。

## 镜像

| 仓库 | 内容 | 构建方 |
|---|---|---|
| `<env>/infini-service-crypto:launcher-<tag>` | launcher 二进制 + `/app/crypto.eif` | `infini-enclave-launcher` 流水线（EIF 用 buildah `--timestamp 0` 可复现构建，PCR0 固定） |
| `<env>/infini-service-crypto:runtime-<tag>` | Amazon Linux Minimal + vsock-proxy + procps-ng | `tools/Jenkinsfile` |

EIF 烘在 launcher 镜像里（`/app/crypto.eif`，与二进制内硬编码路径一致），不再通过 hostPath 分发。

## 运行时依赖

[Launcher DaemonSet](base/resources.yaml) 中的环境变量由以下来源提供。

| 环境变量 | 来源 | 用途 |
|---|---|---|
| `POD_NAME`、`POD_UID` | Downward API 的 `metadata.name`、`metadata.uid` | 将 CertificateRequest 关联到当前 Pod，UID 也用于命名 Enclave |
| `POD_IP` | Downward API 的 `status.podIP` | 注册 Nacos 实例 |
| `CERT_ISSUER` | DaemonSet 的 `env`，test 取 `infini-staging-ca` | 指定签发服务端证书的 ClusterIssuer |
| `KUBERNETES_SERVICE_HOST`、`KUBERNETES_SERVICE_PORT` | kubelet 自动注入 | 访问 Kubernetes API |
| `APP_NACOS_SERVER`、`APP_ENV`、`APP_NACOS_USER`、`APP_NACOS_PWD` | `envFrom` 引用的 `crypto-nacos` Secret | 连接 Nacos |

Launcher 使用 `crypto-enclave-launcher` ServiceAccount 的 Token、CA 和 namespace 访问 Kubernetes API。[命名空间角色](base/resources.yaml) 授予创建和读取 CertificateRequest 的权限。签发用的临时 vsock 端口由 Launcher 启动时分配，无需配置环境变量。

启动前准备 `crypto-bootstrap-identity` Secret 中的 `identity.pem` 和 `identity.key.kms`，并在 Nacos 的 `SVC` 分组配置 `crypto-config`。

`crypto-config` 的端口应与 Service 和就绪探针保持一致。

```json
{
  "port": 8080,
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

测试节点组由 launch template `infini-staging-crypto-enclave` 创建（`EnclaveOptions: Enabled`、`m7i.xlarge`）。
注意：`m7i-flex` 不支持 Nitro Enclaves，不能用 flex 机型。

## 落地顺序

1. 节点组 ACTIVE，并打标签：
   `role=crypto-enclave`、`infini.io/crypto=enclave:NoSchedule`（taint）、`aws-nitro-enclaves-k8s-dp=enabled`；
2. SSM 执行 `deploy/allocator-ssm.sh`；
3. 分别发布 builder、runtime、EIF 和 Launcher；
4. 创建 `crypto-nacos`、`crypto-bootstrap-identity` Secret，写入 Nacos `SVC` 分组的 `crypto-config`；
5. ArgoCD 同步 `overlays/<env>`（含 device plugin）；
6. 验证：节点 allocatable 出现 `aws.ec2.nitro/nitro_enclaves: 4`、launcher Pod 就绪、
   `nitro-cli describe-enclaves` 为 RUNNING、Nacos 出现 `infini-crypto` 实例。
