# crypto-enclave

Nitro Enclaves 加密服务的节点侧组件（infini-staging 试点）。

## 分工

| 层 | 内容 | 管理方式 |
|---|---|---|
| 节点内核 | `nitro_enclaves` 模块、`/dev/nitro_enclaves` | EKS AMI 自带 |
| 节点资源 | allocator 预留 2 vCPU / 768 MiB | [deploy/allocator-ssm.sh](deploy/allocator-ssm.sh) 经 SSM 一次性执行 |
| enclave 设备调度 | `aws.ec2.nitro/nitro_enclaves` 扩展资源 | Nitro Enclaves device plugin（DaemonSet，节点组就绪后部署） |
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

两个 DaemonSet 都限定在专用节点组上：

- `nodeSelector: role=crypto-enclave`
- `toleration: infini.io/crypto=enclave:NoSchedule`

节点组由 launch template `infini-staging-crypto-enclave` 创建（`EnclaveOptions: Enabled`、`m7i.xlarge`）。
注意：`m7i-flex` 不支持 Nitro Enclaves，不能用 flex 机型。

## 落地顺序

1. 节点组 ACTIVE（并打上 `role=crypto-enclave` label 与 `infini.io/crypto=enclave:NoSchedule` taint）；
2. SSM 执行 `deploy/allocator-ssm.sh`；
3. 部署 Nitro Enclaves device plugin（提供 `aws.ec2.nitro/nitro_enclaves`）；
4. 构建并推送 `crypto-enclave`（含 EIF）与 `crypto-enclave-tools` 镜像；
5. 创建 `nacos-client-auth`、`crypto-bootstrap-identity` Secret，写入 Nacos `crypto-config`；
6. ArgoCD 同步 `overlays/staging`；
7. 验证：launcher Pod 就绪、`nitro-cli describe-enclaves` 为 RUNNING、Nacos 出现 `infini-crypto` 实例。
