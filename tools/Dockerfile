FROM public.ecr.aws/amazonlinux/amazonlinux:2023

# nitro-cli / vsock-proxy 来自 Amazon Linux 官方仓库
RUN dnf install -y aws-nitro-enclaves-cli procps-ng iproute && dnf clean all

# 构建期自检：确认两个二进制都在
RUN nitro-cli --version && command -v vsock-proxy

ENTRYPOINT ["/bin/sh"]
