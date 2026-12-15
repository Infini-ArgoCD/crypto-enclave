# crypto enclave 架构说明

本目录记录 crypto（Nitro Enclave 密钥服务）在 infini-staging 的部署架构与证书关系。

## 整体部署架构

![整体架构](./architecture-overview.svg)

按四层从下往上读，即 enclave 的启动链路：

| 层 | 组件 | 职责 |
|---|---|---|
| Nitro Enclave | crypto 服务（EIF，PCR0 固定） | 私钥只在 enclave 内解密；对外提供 mTLS gRPC 50051 |
| Pod 网络层 | enclave-launcher DaemonSet | 加载 EIF，把 enclave 的 vsock 50051 代理为 Pod 的 8080，并注册 Nacos |
| EKS 节点 | vsock-proxy / allocator / device plugin | vsock → HTTPS 代理（8000 KMS、8001 SM、8002 RA）；1024 MiB hugepages；`nitro_enclaves` 资源 |
| AWS 控制面 | KMS / Secrets Manager / Roles Anywhere | attested 解密、业务 Secret、临时凭证 |

两条链路：

- 绿色实线 = 启动期凭证链：enclave 主动出站，经 vsock-proxy 访问 AWS。
- 中性实线 = 运行期请求：BFF 经 Nacos 拿到 Pod IP，通过 mTLS 8080 调用。

## 证书调用关系

![证书关系](./certificate-relations.svg)

1. [服务证书](CERTIFICATES.md)由每个 Enclave 使用内存中的独立私钥生成 CSR。Launcher 通过动态 vsock 端口转发给 cert-manager。签发成功后才开放业务流量。
2. Crypto 的 mTLS 服务证书申请 7 天有效期，由 Enclave 提前 48 小时续期。客户端继续校验原有 DNS SAN 和信任链。
3. `crypto-enclave-identity` 仅用于 Roles Anywhere，独立更新 `crypto-bootstrap-identity` 后滚动重启 Launcher。业务策略保留可信 CA 和业务密钥密文。
4. 自动审批依赖集群授权，无法独立证明请求来自某个 EIF。

## 相关文档

- [生产环境踩坑清单](./PRODUCTION-LESSONS.md)
