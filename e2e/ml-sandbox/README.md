<!-- SPDX-License-Identifier: Apache-2.0 -->

# ML sandbox image

A sandbox image with Python 3.12, PyTorch (torch, torchvision, torchaudio), NumPy, SciPy, pandas, scikit-learn, matplotlib, Hugging Face transformers, datasets and accelerate, JupyterLab, and the Claude Code and Codex CLIs. It runs as the `sandbox` user.

Build it with the same engine your gateway uses:

```shell
docker build -t ml-sandbox e2e/ml-sandbox
```

PyTorch is the CPU build by default. For NVIDIA GPUs, pick a CUDA wheel index:

```shell
docker build --build-arg TORCH_INDEX=https://download.pytorch.org/whl/cu128 -t ml-sandbox:cuda e2e/ml-sandbox
```

Pin versions with `--build-arg PYTHON_VERSION=…`, `CLAUDE_CODE_VERSION=…` and `CODEX_VERSION=…`.

Create a sandbox from it:

```shell
openshell sandbox create --from ml-sandbox -- claude
```

A remote gateway needs the image pushed to a registry it can pull from.

## Policy

The sandbox policy must let the agents reach their APIs. The CLIs come from npm, so the binaries a policy or provider profile names are:

- Claude Code: `/usr/local/bin/claude`, which resolves to `/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe`
- Codex: `/usr/local/bin/codex`, which resolves to `/usr/local/lib/node_modules/@openai/codex/bin/codex.js`, run by `/usr/local/bin/node`

Start from `providers/claude-code.yaml` and `providers/codex.yaml` and change their `binaries` to these paths. Downloading models or datasets also needs `huggingface.co` and its CDN hosts, and `pip install` needs `pypi.org` and `files.pythonhosted.org`.
