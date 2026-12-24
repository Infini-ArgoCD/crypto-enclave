FROM docker.io/library/golang:1.24 AS oras
RUN CGO_ENABLED=0 GOBIN=/out go install oras.land/oras/cmd/oras@v1.2.2

FROM public.ecr.aws/amazonlinux/amazonlinux:2023 AS nitro
RUN dnf install -y aws-nitro-enclaves-cli && dnf clean all && nitro-cli --version
ENTRYPOINT ["/bin/sh"]

# Jenkins 构建专用，Docker API 只在构建 EIF 时启动。
FROM nitro AS builder
COPY --from=oras /out/oras /usr/local/bin/oras
RUN dnf install -y buildah docker awscli-2 jq git-core && dnf clean all && \
    buildah --version && docker --version && dockerd --version && \
    aws --version && oras version && jq --version && git --version && command -v sha256sum

# build-enclave 还需要开发包中的内核、启动参数和打包工具。
RUN dnf install -y aws-nitro-enclaves-cli-devel && dnf clean all && \
    cd /usr/share/nitro_enclaves/blobs && \
    test -s cmdline && test -s bzImage && test -x init && test -x linuxkit

# 节点只需要代理、动态库和探针使用的 pgrep，避免引入 Nitro CLI 的 Docker 依赖。
FROM public.ecr.aws/amazonlinux/amazonlinux:2023-minimal AS runtime
COPY --from=nitro /usr/bin/vsock-proxy /usr/bin/vsock-proxy
RUN dnf install -y --setopt=install_weak_deps=0 procps-ng libgcc && dnf clean all && \
    vsock-proxy --help >/dev/null && pgrep --version
ENTRYPOINT ["/bin/sh"]
