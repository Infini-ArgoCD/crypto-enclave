#!/bin/bash
# 节点层唯一需要的东西：内核模块 + allocator 资源预留。
# vsock-proxy 与 enclave 启动器都在 DaemonSet 里（base/），不要在这里装。
set -euxo pipefail

# 1. 内核模块（AL2023 的 EKS AMI 默认带 nitro_enclaves，缺失时补 kernel-modules-extra）
modprobe nitro_enclaves || {
  dnf install -y kernel-modules-extra
  modprobe nitro_enclaves
}
ls -l /dev/nitro_enclaves

# 2. allocator 包（同时会装上 host 侧的 nitro-cli，保留无害）
dnf install -y aws-nitro-enclaves-cli

# 3. 预留 2 vCPU / 768 MiB（kubelet 看不到这部分，需在节点 kube-reserved 里同步扣减）
mkdir -p /etc/nitro_enclaves
cat > /etc/nitro_enclaves/allocator.yaml <<'EOF'
---
memory_mib: 768
cpu_count: 2
EOF
systemctl enable --now nitro-enclaves-allocator.service
systemctl restart nitro-enclaves-allocator.service

# 4. host 侧单端口代理不再需要，关掉避免与 DaemonSet 的 8000/8001/8002 冲突
systemctl disable --now nitro-enclaves-vsock-proxy.service 2>/dev/null || true

# 5. 自检
systemctl is-active nitro-enclaves-allocator.service
cat /proc/meminfo | grep -iE 'hugepages_total|hugepages_free'
nproc
