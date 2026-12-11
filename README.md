# crypto-enclave

Nitro Enclaves 加密服务的节点侧组件（infini-staging 试点）。

## 分工

| 层 | 内容 | 管理方式 |
|---|---|---|
| 节点内核 | `nitro_enclaves` 模块、`/dev/nitro_enclaves` | EKS AMI 自带 |
| 节点资源 | allocator 预留 2 vCPU / 768 MiB | [deploy/allocator-ssm.sh](deploy/allocator-ssm.sh) 经 SSM 一次性执行 |
| 节点出口 | vsock-proxy 8000/8001/8002 | `base/daemonset-vsock-proxy.yaml`（GitOps） |
| Enclave 生命周期 | `nitro-cli run-enclave` 监督 | `base/daemonset-launcher.yaml`（GitOps） |
| 工具镜像 | nitro-cli + vsock-proxy | `tools/Dockerfile` → ECR `crypto-enclave-tools` |

allocator 之所以留在节点层：它要把 vCPU 和大页内存从宿主机上真实扣掉，容器无权替 kubelet 做这个资源裁决。

## 调度约束

两个 DaemonSet 都限定在专用节点组上：

- `nodeSelector: role=crypto-enclave`
- `toleration: infini.io/crypto=enclave:NoSchedule`

节点组由 launch template `infini-staging-crypto-enclave` 创建（`EnclaveOptions: Enabled`、`m7i.xlarge`）。

## 落地顺序

1. 节点组 ACTIVE；
2. SSM 执行 `deploy/allocator-ssm.sh`；
3. 构建并推送 `crypto-enclave-tools` 镜像到 ECR；
4. ArgoCD 同步 `overlays/staging`；
5. 把 EIF 放到节点 `/opt/infini/crypto/crypto.eif`（launcher 会自动拉起，缺失时只等待不重启）。
