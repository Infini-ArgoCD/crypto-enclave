# Crypto 证书管理

## 服务端 mTLS

每个 Enclave 独立生成 ECDSA P-256 密钥。Launcher 将 CSR 提交给 `infini-staging-ca`，通过 cert-manager 的[自动审批流程](https://cert-manager.io/docs/policy/approval/)获取公开证书链。服务私钥不会出现在 Launcher、Kubernetes Secret 或 Secrets Manager 中。

- Launcher 使用自己的 ServiceAccount，仅需在 `crypto-enclave` 中创建、读取 CertificateRequest。它不能通过本角色审批请求或写入 Secret。vsock-proxy 不复用该账号，且关闭 API Token 自动挂载。
- 申请对象包含公开 CSR 和签发的证书。它们随所属 Pod 删除。每个实例申请 7 天的服务证书，提前 48 小时自行换钥续签，无需重启。
- 自动审批不校验 PCR。Kubernetes RBAC 不能把 create 限制到具体 SAN、用途或签发者。控制 Launcher 或它的 ServiceAccount 可能导致冒名签发。应隔离签发者、限制其他申请路径，尤其避免让同一通用签发权限可以申请受 Roles Anywhere 信任的身份。

## 上线顺序

1. 核实 cert-manager 的 ClusterIssuer 已就绪且自动审批可用，检查 `CERT_ISSUER`、ServiceAccount、Token 挂载及访问 Kubernetes API 的网络策略。
2. 将新 EIF 的 PCR0 加入两把 KMS 密钥的允许列表，暂时保留旧 PCR0。将匹配的新 Launcher 与新 EIF 一同构建，更新对应 overlay 的镜像版本。部署前先在业务 Secret 顶层设置 `ca.crt`，仅有 `tls.ca.crt` 会导致新版启动失败。旧实例仍需原有的 `tls` 对象。
3. 先同步 [证书申请权限](../base/rbac-certificate-request.yaml)，再滚动更新 Launcher DaemonSet。确保镜像中的 Launcher 与 EIF 配套，启动包必须包含签发端口。
4. 按实例检查 CertificateRequest 的 Approved、Ready 与 Pod 就绪状态，并验证 BFF 新建 mTLS 连接。若需回滚到旧版本，需保留对应的旧 Secret 版本和 PCR0。
5. 旧版本退出且回滚窗口结束后，移除旧 `tls` 对象并撤销旧 PCR0。旧双用途证书在过期或撤销前仍可能有效，需独立完成身份轮换和旧证书退役。

```sh
kubectl -n crypto-enclave get certificaterequests.cert-manager.io
kubectl -n crypto-enclave rollout status daemonset/enclave-launcher
```

## Roles Anywhere 启动身份

`crypto-enclave-identity` 只申请客户端身份。它的源私钥仍在 Kubernetes Secret 中，必须限制读取权限。若要求该身份私钥也不经集群，请在可信环境另行制备证书和 KMS 密文。业务服务证书续签不会更换启动身份。

在受信任工作站监控启动身份到期时间。仅在更新 Roles Anywhere 启动身份时手动运行[轮换脚本](../deploy/rotate-bootstrap-identity.sh)。每次更新身份前先核对 AWS 账号、区域、启动 KMS 密钥和 kubectl 当前集群。以下脚本的非预览模式会读取源身份私钥并在本机临时目录转为 PKCS#8，使用启动 KMS 密钥封装，再更新 `crypto-bootstrap-identity` 并滚动重启 Launcher。脚本不访问业务 Secret。优先使用内存临时目录。

```sh
./deploy/rotate-bootstrap-identity.sh --dry-run
./deploy/rotate-bootstrap-identity.sh
```
