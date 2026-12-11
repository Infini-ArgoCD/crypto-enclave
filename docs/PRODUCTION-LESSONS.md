# 生产上线避坑清单

本文记录 staging 环境从零跑通 Nitro Enclave 加密服务过程中实际踩到的所有问题。
每条都给出**症状 → 根因 → 修复**，生产环境照此逐项核对。

---

## 一、构建与镜像（PCR0 可复现性）

### 1.1 `docker build` 导致 PCR0 每次漂移

**症状**：同一份源码两次构建，EIF 的 PCR0 完全不同；`PCR1` 相同但 `PCR0/PCR2` 变化。

**根因**：镜像 layer 的 mtime 等元数据不确定，即使设 `SOURCE_DATE_EPOCH`、`touch -d @epoch main`，BuildKit 的 `COPY` 层仍非确定。

**修复**：改用 buildah + 固定时间戳。

```bash
unset SOURCE_DATE_EPOCH          # 必须！与 --timestamp 同设会报 ambiguous
buildah bud --storage-driver vfs --isolation chroot --timestamp 0 --no-cache -t <img> .
```

- **必须 `--storage-driver vfs`**：容器内嵌套 overlay 会报 `overlay is not supported over overlayfs`
- **必须 `--isolation chroot`**：rootless/默认隔离在 vfs 下不稳定
- 代价：比 overlay 慢（无 CoW），构建约 5-8 分钟

### 1.2 distroless base 必须固定 digest

**症状**：改了 Dockerfile 后 PCR0 突然变化，KMS 策略失效。

**根因**：`FROM gcr.io/distroless/cc-debian13:nonroot` 没有 `@sha256`，每次拉最新标签。

**修复**：`FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd`

### 1.3 `ENTRYPOINT ["./main"]` 在 buildah 产物中失效

**症状**：enclave console 报 `execvpe: ./main: No such file or directory`，但 `docker build` 的镜像正常。

**根因**：buildah（vfs + chroot）构建时 `WORKDIR` 未能正确写入镜像 config，相对路径的 entrypoint 落到了 `/`。

**修复**：entrypoint 一律用**绝对路径** `ENTRYPOINT ["/app/main"]`，不要依赖 `WORKDIR`。

### 1.4 builder 容器缺少 `nitro-cli` 和 Go 1.27

**根因**：KubeSphere 标准 `go` builder 是 Rocky + podman + go1.24，没有 `nitro-cli`，也不满足 Go 版本要求。

**修复**：用 AL2023 + docker(dind) 的 inline podTemplate：

```bash
dnf install -y --setopt=install_weak_deps=False \
  aws-nitro-enclaves-cli aws-nitro-enclaves-cli-devel git awscli tar gzip findutils buildah file
```

- `aws-nitro-enclaves-cli`（非 devel）缺 `blobs/cmdline`，报 E19
- `file` 包缺了会让诊断步骤报 `command not found`（有 `|| true` 兜底不致命）
- builder 镜像全局 `GOSUMDB=off`，pipeline 必须显式 `GOSUMDB=sum.golang.org`

---

## 二、节点与主机层

### 2.1 机型必须支持 Nitro Enclaves

| 机型 | 支持 | 说明 |
|---|---|---|
| `m7i.xlarge` | ✅ | 生产选型 |
| `m7i-flex.xlarge` | ❌ | **flex 系列一律不支持** |

**验证**：`aws ec2 describe-instance-types --instance-types m7i.xlarge --query 'InstanceTypes[0].NitroEnclavesSupport'`

### 2.2 `EnclaveOptions` 只能在实例启动时设置

**症状**：节点跑起来后才发现 enclave 起不来，`/dev/nitro_enclaves` 不存在。

**根因**：该开关是实例启动参数，无法事后修改。

**修复**：**必须用 launch template** 创建节点组：

```json
{"InstanceType":"m7i.xlarge","EnclaveOptions":{"Enabled":true},
 "BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":50,"VolumeType":"gp3","DeleteOnTermination":true}}]}
```

⚠️ EKS 托管节点组**不走 LT 时 `CreateNodegroup` 没有 enclave 参数**，等于无法启用。

### 2.3 节点磁盘 20G 不够

**症状**：Pod 被 `Evicted`，`The node had condition: [DiskPressure]`。且反复出现。

**根因**：默认根卷 20G，AL2023 + containerd 镜像 + buildah 构建临时文件很快占满（实测 76%）。DiskPressure 会连锁驱逐该节点上所有 Pod（含 vsock-proxy、filebeat）。

**修复**：LT 里把根卷设到 **50G gp3**（见 2.2）。已有节点可临时 `modify-volume` + 节点内 `growpart`/`resize2fs` 救急。

### 2.4 allocator 预留 768 MiB 会报 E27

**症状**：`nitro-cli run-enclave` 报 `Insufficient memory`（E27），即使 enclave 只要 768 MiB。

**根因**：nitro-cli 计算时还包含内核/init 的页对齐开销，预留守等于需求时会不足。

**修复**：`/etc/nitro_enclaves/allocator.yaml` 设 `memory_mib: 1024`（512 个 2MB 页）。

### 2.5 allocator 配置文件必须以 `---` 开头

**症状**：allocator 起不来，报 `missing memory reservation`；`dnf reinstall` 也不会覆盖（`%config(noreplace)`）。

**修复**：

```yaml
---
memory_mib: 1024
cpu_count: 2
```

### 2.6 kubelet 必须先于 allocator 之后重启

**症状**：launcher 永久 `Pending`，事件显示 `Insufficient hugepages-2Mi`；但节点上 `/proc/meminfo` 明明有大页。

**根因**：kubelet 启动早于 allocator 占用大页，导致 allocatable 里 `hugepages-2Mi: 0`。

**修复**：allocator 配好并启动后，**`systemctl restart kubelet`**。验证：

```bash
kubectl get node <node> -o jsonpath='{.status.allocatable.hugepages-2Mi}'   # 应为 1Gi
```

### 2.7 新增 enclave 节点必须自动装 allocator

**问题**：allocator 不在 EKS AMI 里（内核模块有，cli 包没有），新节点加入后不会自动具备。

**修复**：SSM Association 按 EKS 自动打的 tag 匹配：

```bash
aws ssm create-association \
  --name AWS-RunShellScript \
  --association-name crypto-enclave-allocator-bootstrap \
  --targets "Key=tag:eks:nodegroup-name,Values=enclave" \
  --parameters file://assoc-params.json
```

- 匹配 `eks:nodegroup-name = enclave`（EKS 自动打，无需手工维护）
- 不加 `--apply-only-at-cron-interval` 时，**新实例注册即执行**
- 生产若新增第二套节点组（如 `enclave-prod`），要把组名加进 `Values`

**扩容 enclave 节点的完整步骤**：

1. 扩容节点组：`aws eks update-nodegroup-scaling-config --nodegroup-name enclave --desired-size N`
2. 等待 Association 自动装好 allocator（几分钟），验证 `systemctl is-active nitro-enclaves-allocator`
3. K8s label 由节点组配置自动打（`role=crypto-enclave` + `aws-nitro-enclaves-k8s-dp=enabled`），无需手工
4. 新节点的 DaemonSet（device plugin → vsock-proxy → launcher）自动起
5. ⚠️ 每台节点会独立跑一个 enclave，各自注册到 Nacos `infini-crypto`

---

## 三、运行时与启动

### 3.1 launcher 容器必须请求 hugepage

**症状**：enclave 启动报 `Insufficient memory`，但节点资源充足。

**根因**：容器的 cgroup hugetlb 配额为 0，看不到节点的大页。

**修复**：

```yaml
resources:
  requests: {cpu: 60m, memory: 64Mi, hugepages-2Mi: 1Gi}
  limits:   {cpu: 500m, memory: 2Gi, hugepages-2Mi: 1Gi}
```

- `hugepages-2Mi` **必须同时出现在 requests 和 limits**（且相等，否则调度器拒绝）
- `memory` limit 不能太小（256Mi 不够）

### 3.2 device plugin 资源名与 DaemonSet 配置

- 广告的资源名是 **`aws.ec2.nitro/nitro_enclaves`**（扩展资源必须带 `/`）
- 官方 DaemonSet 用 nodeSelector `aws-nitro-enclaves-k8s-dp: enabled`
- 镜像 `public.ecr.aws/aws-nitro-enclaves/aws-nitro-enclaves-k8s-device-plugin:0.4.2`

### 3.3 vsock-proxy 用位置参数，没有 `--port`

**症状**：`unexpected argument '--port' found`。

**修复**：`vsock-proxy <local_port> <remote_addr> <remote_port> --config <yaml>`

```bash
vsock-proxy 8000 kms.ap-east-1.amazonaws.com 443 --config /etc/vsock/8000.yaml
```

端口约定：**8000 KMS / 8001 Secrets Manager / 8002 Roles Anywhere**。

### 3.4 vsock-proxy 探针不能匹配自身

**症状**：容器反复被 liveness 重启。

**根因**：`pgrep -f 'vsock-proxy 800[012]'` 会把**执行探针的 shell 自身**匹配进去（其命令行含该串），计数变 4，`grep -q 3` 永远失败。

**修复**：锚定行首 `pgrep -cf '^vsock-proxy 80'`，或用 `pgrep -x vsock-proxy`。

### 3.5 launcher 日志出现 `EOF` 就是 enclave 启动失败

**判读方法**：`deliver` 在**等待 enclave 回 1 字节 ack**。若 enclave 内部启动失败，会直接关闭连接 → launcher 读到 EOF → defer 里 `terminate-enclave` → 退出 CrashLoop。

**注意**：launcher 日志本身**不包含 enclave 内部错误**。要定位必须取 enclave console：

```bash
timeout 30 nitro-cli run-enclave --eif-path /tmp/x.eif --cpu-count 2 --memory 768 \
  --debug-mode --attach-console > /tmp/console.log 2>&1
grep -iE 'execvpe|panic|fatal|denied' /tmp/console.log
```

（launcher 本身没有 debug 开关，只能用 S3 上的 EIF 手工跑）

### 3.6 bootstrap 顺序决定失败点

`service.NewServer` 内部依次：**GetSecretValue（业务策略）→ ParsePolicy → 解 TLS 私钥 → 解各业务密钥**。
任何一步失败都不会回 ack，表现为 launcher EOF。

定位技巧：结合 CloudTrail 判断走到了哪一步（KMS `Decrypt` 是 management event 有记录；Secrets Manager `GetSecretValue` 是 data event **默认不记录**，不能靠它判断）。

---

## 四、AWS 权限与策略

### 4.1 业务策略 Secret 必须由 `json.dumps` 生成

**症状**：`ParsePolicy` 报 `invalid policy secret JSON`，enclave 4 秒内退出。

**根因**：手工粘贴 PEM 到 JSON 时，换行是**裸控制字符**，`json.Unmarshal` 直接失败（`Invalid control character`）。

**修复**：永远用代码生成，不要手写：

```python
json.dump(policy, open('/tmp/policy.json','w'))   # 自动把 \n 转义
aws secretsmanager put-secret-value --secret-id <arn> --secret-string file:///tmp/policy.json
```

### 4.2 `private-key-ciphertext` 必须是 hex 编码的 KMS 密文

**症状**：`decode TLS private key ciphertext` 失败，或 `unwrap TLS private key` 失败。

**根因**：填了明文 PEM，而代码要求：

```go
ciphertext, _ := hex.DecodeString(material.PrivateKeyCiphertext)   // hex!
der, _ := unwrap(ctx, keyID, ciphertext)                          // KMS Decrypt
pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})   // PKCS#8
```

**修复**：

```bash
openssl pkcs8 -topk8 -nocrypt -in key.pem -outform DER -out key.der
aws kms encrypt --key-id <业务key> --plaintext fileb://key.der \
  --query CiphertextBlob --output text | base64 -d > key.kms
xxd -p -c 4096 key.kms | tr -d '\n'    # → 填入 private-key-ciphertext
```

注意是 **PKCS#8**（`PRIVATE KEY`），不是 SEC1（`EC PRIVATE KEY`）。

### 4.3 业务 KMS key 也要配 attested 策略

**症状**：`UnrecognizedClientException` / `AccessDenied`，enclave 在解 TLS 私钥时退出。

**根因**：只给 identity key 配了 attested 策略，忘了业务 key。enclave 解业务密钥同样走带 attestation 的 `Decrypt`。

**修复**：业务 key 同样加两条（Allow with attestation + Deny without attestation），Principal 是 Roles Anywhere 的运行角色。

### 4.4 KMS key policy 的 Principal 必须是存在的角色 ARN

**症状**：`MalformedPolicyDocumentException - Policy contains a statement with one or more invalid principals`。

**根因**：Principal 里写的角色不存在（或名字写错）。

**修复**：先 `aws iam get-role --role-name <name>` 确认 ARN，再填。

### 4.5 `kms-key-id` 必须与 identity key 不同

代码有硬校验：`cfg.KMSKeyID == identityKey` 直接报 `policy requires ... a separate business kms-key-id`。

### 4.6 角色最小权限

- `infini-crypto-test-role`（enclave 内运行角色）：只给 `secretsmanager:GetSecretValue`（限定 Secret ARN）+ `kms:Decrypt`（限定业务 key）
- `crypto-enclave-launcher`（Pod IRSA 角色）：只给启动所需权限

---

## 五、Pipeline

### 5.1 私有 Go 模块认证：每个容器都要配

**症状**：`fatal: could not read Username for 'https://github.com': terminal prompts disabled`。

**根因**：git 凭据写在 Checkout 阶段（默认容器），而 Build 在 `container('go')` 里执行，**两个容器的 `$HOME` 不共享**，`.gitconfig` 丢失。

**修复**：Build 阶段也包一层 `withCredentials`，并在 `sh` 开头重新写：

```groovy
git config --global url."https://${GH_USER}:${GH_TOKEN}@github.com/infini-money/".insteadOf "https://github.com/infini-money/"
```

### 5.2 死参数 / 死代码：`SPECS_TAG`、`contracts.ref`

**症状**：构建失败在 `readFile('.github/contracts.ref')`（`NoSuchFileException`），或 `replacement directory ../infini-api-specs does not exist`。

**根因**：

- `contracts.ref` 的内容与 `go.mod` 伪版本尾部的 commit 完全冗余，且 checkout 出来的目录无人使用
- `SPECS_TAG` 对应 `git clone` 的 specs 目录同样无人使用（`replace` 被注释时）
- 更坑的是 Build 阶段有 `sed` 把 `// replace` 解注释，主动制造依赖

**修复**：全部删除。依赖版本唯一来源是 `go.mod` 的 `require`，配合 `GOPRIVATE` 走 git 直连。

### 5.3 更新 overlay 的 sed 不要污染其他镜像的 tag

**症状**：`vsock-proxy` 报 `ImagePullBackOff`，镜像 tag 不存在。

**根因**：launcher 流水线用 `sed` 批量改 `newTag`，把 `crypto-enclave-tools` 的 tag 也改成了 launcher 的 tag。

**修复**：sed 只匹配 launcher 那一行（按 `name` 上下文精确定位），或改用 `kustomize edit set image`。

### 5.4 AL2023 的 awscli 不认 `--expected-bucket-owner`

**症状**：`ParamValidation: Unknown options: --expected-bucket-owner`。

**修复**：去掉该参数（桶在本账号、IAM 已限定资源，非必需）。

### 5.5 `kubectl cp` 大文件会截断

**症状**：59MB 的 EIF 拷出来只有 56MB，sha256 不匹配。

**修复**：大文件在 Pod/节点内直接 `aws s3 cp`，不要跨 `kubectl cp`。

---

## 六、上线前检查清单

### 构建

- [ ] Dockerfile base 有 `@sha256` digest pin
- [ ] `ENTRYPOINT` 用绝对路径
- [ ] 构建用 buildah + `--timestamp 0` + vfs + chroot
- [ ] 连续两次冷构建 PCR0 一致

### 节点

- [ ] 机型支持 enclave（非 flex）
- [ ] LT 有 `EnclaveOptions.Enabled=true`
- [ ] LT 根卷 ≥ 50G gp3
- [ ] allocator.yaml 有 `---` 头、`memory_mib: 1024`
- [ ] allocator 启动后重启过 kubelet，`hugepages-2Mi=1Gi`
- [ ] SSM Association 已配，新节点自动装 allocator
- [ ] 节点组 labels：`role=crypto-enclave` + `aws-nitro-enclaves-k8s-dp=enabled`
- [ ] device plugin 1/1，`aws.ec2.nitro/nitro_enclaves: 4`

### KMS / IAM

- [ ] identity key 与业务 key **各自**都有 attested Allow + 无证明 Deny
- [ ] 两条策略的 `PCR0`/`ImageSha384` 与**当前要部署的 EIF** 一致
- [ ] PCR3 与节点角色 ARN 的哈希一致
- [ ] 运行角色权限最小化

### 业务策略 Secret

- [ ] 用 `json.dumps` 生成，PEM 换行已转义
- [ ] `private-key-ciphertext` 是 hex 编码的 KMS 密文（PKCS#8）
- [ ] `kms-key-id` ≠ identity key
- [ ] `keys` 非空（若业务需要固定密钥）
- [ ] `callers` 权限矩阵与业务确认

### 部署

- [ ] launcher 请求 `hugepages-2Mi: 1Gi`（requests 与 limits 相等）
- [ ] `memory` limit ≥ 2Gi
- [ ] vsock-proxy 用位置参数、探针锚定行首
- [ ] vsock-proxy allowlist 覆盖 8000/8001/8002
- [ ] Secret `crypto-bootstrap-identity` 已就位

### 验收

- [ ] launcher 稳定 `1/1 Running`（无 CrashLoop）
- [ ] 节点上 `nitro-cli describe-enclaves` 有 RUNNING 实例
- [ ] Nacos 出现 `infini-crypto` 实例
- [ ] 从集群内 Pod 走 mTLS 调通一次 `Generate`
- [ ] 负向：换一台非 enclave 机器伪造请求 → `AccessDenied`

---

## 七、已知遗留（staging 当前状态）

| 项 | 状态 |
|---|---|
| 业务 Secret `keys` 为空 | 仅允许 `Generate`，无法用固定密钥加解密 |
| mTLS 私钥曾以明文出现在聊天记录 | test 环境可接受；上生产前重新签发 |
| Roles Anywhere 不支持 `attributeMappings`（该 API 版本） | 该 CA 签发的任何证书都能换到同一角色，靠角色权限最小化兜底 |
| launcher 流水线 sed 仍会改所有 newTag | 已用 ECR 补 tag 绕过，根源待修 |
