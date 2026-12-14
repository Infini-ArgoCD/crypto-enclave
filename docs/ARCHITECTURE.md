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

要点：

1. `crypto-enclave-identity`、`infini-site-client-tls`、`infini-bff-client-tls` 共用同一个 CA（`infini-staging-root-ca`），但彼此独立，互不影响。
2. site / BFF 证书为 7 天有效期，由 cert-manager 提前 48 小时自动续签；crypto 证书为 1 年，需要人工同步到 Secrets Manager 与 bootstrap Secret。
3. BFF 是两条 mTLS 链路的共同起点：向 site 和 crypto 调用时，双方都用同一个 CA 校验对端证书。
4. crypto 的 identity 证书额外用于 Roles Anywhere 换取临时 AWS 凭证，这条链路不经过 site/BFF。

## 相关文档

- [生产环境踩坑清单](./PRODUCTION-LESSONS.md)
