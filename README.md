# Qwen4-35B-A3B on Gyro Engine (Docker)

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

`run.sh` downloads Qwen4-35B-A3B and its vision projector for Gyro Engine, launches the published headless Docker
image, and waits until the model is loaded with vision and MTP drafting enabled before returning.

> **Note:** The published Gyro Engine Docker image (`ghcr.io/agentionai/gyro-engine:0.1.0-beta.19`) does **not**
> support Qwen4 `Q8_0` files and predates Qwen4 `DFlash2` support. This script therefore runs
> **Qwen4-35B-A3B AP-Q4_K_XL**, which uses Gyro Engine's built-in MTP drafting.

## Requirements

- AMD Strix Halo (`gfx1151`) machine with `/dev/kfd` and `/dev/dri`
- Docker Engine (the daemon must be reachable)
- User in the `render` and `video` groups
- `curl` and `python3` (used to load the model through the local engine API)
- `uvx` (only needed when a file has to be downloaded)
- About 46 GB of free disk space for the model and vision projector

## Usage

```bash
cd ~/github/gyro-engine
./run.sh
```

`run.sh` starts the container, waits for the engine API, loads the model at the configured context length with vision
and drafting enabled, verifies that the model reports loaded with vision on, and only then exits. Open the UI URL it
prints to chat.

Stop the server with:

```bash
docker stop gyro-engine
```

Re-running `./run.sh` replaces the existing `gyro-engine` container. Settings, chats, and cached data are kept.

Example with a smaller context:

```bash
CTX=32768 ./run.sh
```

## Model handling

The script manages two files:

| File | Size | Purpose |
|---|---:|---|
| `Qwen4-35B-A3B-AP-Q4_K_XL.gguf` | 44,860,190,976 bytes | Target model |
| `mmproj-F16.gguf` | 899,283,392 bytes | Vision projector |

Each file is looked up in this order:

1. `~/github/gyro-engine/models/<file>` (local models directory).
2. Download into `~/github/gyro-engine/models` from
   [`agentionai/Qwen4-35B-A3B-AP-GGUF`](https://huggingface.co/agentionai/Qwen4-35B-A3B-AP-GGUF) at the revision
   pinned in `run.sh`:

   ```bash
   uvx --from huggingface_hub hf download \
     agentionai/Qwen4-35B-A3B-AP-GGUF \
     Qwen4-35B-A3B-AP-Q4_K_XL.gguf mmproj-F16.gguf \
     --revision 09d02f7f347ceea19b544373b2d43925309095f1 \
     --local-dir ~/github/gyro-engine/models
   ```

Downloads are verified against the expected size and SHA-256. If the download is slow anonymously, sign in to
Hugging Face first or set `HF_TOKEN` in the environment.

### Existing `~/qwen4/models` files

The Q8_0 shards and DFlash2 files in `~/qwen4/models` are for `llama.cpp`/`gufo` and are not usable by the Gyro Engine
Docker image. `~/qwen4/models/mmproj-BF16.gguf` is also not the projector Gyro Engine expects; the matching file is
`mmproj-F16.gguf`. Compatible files found in `~/qwen4/models` are mounted read-only; missing files are downloaded into
`~/github/gyro-engine/models`.

## Model loading and vision

After the container is up, `run.sh` calls the local engine API on `127.0.0.1:8090`:

- `vision: true` enables image input using the mounted `mmproj-F16.gguf`.
- `draft: true` enables Gyro Engine's built-in MTP drafter.
- The context length comes from `CTX` (default `262144`).
- The script polls until the model reports `loaded: true` and `vision: true`, then returns.

The load endpoint is local-only, so `run.sh` must run on the engine machine. With the default `BIND=0.0.0.0` (or
`BIND=127.0.0.1`), `127.0.0.1:8090` is reachable for this call. Loading models from another machine is rejected by the
engine.

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `CONTAINER_NAME` | `gyro-engine` | Docker container name |
| `BIND` | `192.168.1.191` | Listen address, passed to the container as `GYRO_LISTEN` (use `127.0.0.1` to keep the UI and API local-only) |
| `CTX` | `262144` | Context length used when loading the model |
| `LOAD_TIMEOUT` | `300` | Seconds to wait for the model to finish loading |
| `GYRO_API_KEY` | unset | Optional API key passed to the container for `/v1` requests |
| `HF_TOKEN` | unset | Optional Hugging Face token used by `hf download` |

The model repository, revision, filenames, sizes, checksums, and Docker image are constants at the top of `run.sh`.

## Testing the API

When `run.sh` returns, the model is already loaded, so the OpenAI-compatible API on port `8090` is ready:

```bash
curl -s http://<engine-ip>:8090/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b-ap-q4_k_xl","messages":[{"role":"user","content":"Say hello in one short sentence."}],"max_tokens":64}' \
  | python3 -m json.tool
```

If `GYRO_API_KEY` is set, add `-H "Authorization: Bearer $GYRO_API_KEY"`.

## Docker details

The container follows the [Gyro Engine Docker setup](https://github.com/agentionai/gyro-engine#docker-headless-machines):

- Image: `ghcr.io/agentionai/gyro-engine:0.1.0-beta.19`
- Runs as the current user with host networking and GPU device access
- Persistent host directories:
  - `~/.local/share/gyro-engine` — engine data and models
  - `~/.config/gyro-engine` — settings
  - `~/.cache/gyro-engine` — cache
- The model and vision projector are bind-mounted individually at their expected filenames under
  `~/.local/share/gyro-engine/models` in the container
- The UI listens on port `8091`; the OpenAI-compatible API listens on port `8090` (`/v1`), both on `BIND` (default `0.0.0.0`)

To keep the UI and API reachable only from the local machine:

```bash
BIND=127.0.0.1 ./run.sh
```

## License

Released under the **MIT + NO CLAUDE License (`MITNC-1.0`, `LicenseRef-MITNC-1.0`)** — see [`LICENSE`](LICENSE). Permissive MIT-style rights (use, copy, modify, merge, publish, distribute, sublicense, and/or sell, including commercial and research use) are granted to everyone except Excluded Parties as defined in Section 2 of [`LICENSE`](LICENSE).
