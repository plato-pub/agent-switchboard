# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0

# Sandbox image with a typical Python ML stack plus the Claude Code and Codex CLIs.
#
#   docker build -t ml-sandbox e2e/ml-sandbox
#   docker build --build-arg TORCH_INDEX=https://download.pytorch.org/whl/cu128 -t ml-sandbox:cuda e2e/ml-sandbox

FROM docker.io/library/node:22-bookworm-slim

ARG PYTHON_VERSION=3.12
# CPU wheels by default; pass a CUDA index (for example .../whl/cu128) for GPU hosts.
ARG TORCH_INDEX=https://download.pytorch.org/whl/cpu
ARG CLAUDE_CODE_VERSION=latest
ARG CODEX_VERSION=latest

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    UV_PYTHON_INSTALL_DIR=/opt/python \
    UV_LINK_MODE=copy \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl git iproute2 jq less procps ripgrep vim-tiny \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /usr/local/bin/

RUN uv venv --python "$PYTHON_VERSION" /opt/venv \
    && uv pip install --no-cache --index-url "$TORCH_INDEX" torch torchvision torchaudio \
    && uv pip install --no-cache \
        numpy scipy pandas scikit-learn matplotlib \
        transformers datasets accelerate safetensors \
        jupyterlab ipykernel tqdm

RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" "@openai/codex@${CODEX_VERSION}" \
    && npm cache clean --force

RUN groupadd -r sandbox && useradd -r -g sandbox -d /sandbox -m -s /bin/bash sandbox
USER sandbox
WORKDIR /sandbox

CMD ["/bin/bash"]
