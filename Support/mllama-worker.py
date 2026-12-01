"""Lit Loop's private MLX-VLM worker. The app owns the HTTP listener."""
import fcntl
import io
import json
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import traceback
import venv


# This release includes the Mllama chunked image-prefill fix from PR #2249.
VERSION = "0.8.1"
REQUIREMENTS = (f"mlx-vlm=={VERSION}", "mlx==0.32.5", "transformers==5.24.1", "mlx-audio==0.6.9")


def install(root, folder, context, protocol):
    if platform.machine() != "arm64" or not (3, 11) <= sys.version_info[:2] <= (3, 14):
        raise RuntimeError("Install Python 3.11–3.14 for Apple silicon and retry.")
    env = Path(root) / (f"mlx-vlm-{VERSION}-" + sys.implementation.cache_tag)
    env.mkdir(mode=0o700, parents=True, exist_ok=True)
    python = env / "bin" / "python"
    ready = env / ".ready"
    with (env / ".setup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (ready.is_file() and python.is_file()):
            venv.EnvBuilder(with_pip=True).create(env)
            child = subprocess.Popen(
                [python, "-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check",
                 "--only-binary=:all:", "--index-url", "https://pypi.org/simple", *REQUIREMENTS],
                stdin=subprocess.DEVNULL,
                stdout=sys.stderr,
                env={**os.environ, "PIP_CONFIG_FILE": os.devnull},
                start_new_session=True,
            )

            def cancel(_signal, _frame):
                raise SystemExit(1)

            previous = signal.signal(signal.SIGTERM, cancel)
            try:
                if child.wait() != 0:
                    raise RuntimeError("Could not install the pinned MLX-VLM packages. Check access to PyPI and retry.")
            finally:
                signal.signal(signal.SIGTERM, previous)
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
            ready.touch()
    os.dup2(protocol.fileno(), sys.stdout.fileno())
    os.execv(python, [str(python), "-I", __file__, "serve", folder, context])


def serve(folder, context, emit):
    from importlib.metadata import version
    from base64 import b64decode

    if version("mlx-vlm") != VERSION:
        raise RuntimeError("The managed MLX-VLM installation has the wrong version. Remove its Python environment and retry.")

    # All inference inputs and model files are local. Do not resolve Hub files or load repository code.
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
    from mlx_vlm import load, stream_generate
    from mlx_vlm.prompt_utils import get_chat_template
    from mlx_vlm.utils import should_add_special_tokens
    from PIL import Image

    model, processor = load(str(Path(folder).resolve(strict=True)), trust_remote_code=False, local_files_only=True)
    tokenizer = processor.tokenizer
    emit(status="ready")
    for line in sys.stdin:
        try:
            with open(json.loads(line), encoding="utf-8") as file:
                request = json.load(file)
            images = []
            for message in request["messages"]:
                for part in message["content"]:
                    if part["type"] == "image":
                        with Image.open(io.BytesIO(b64decode(part.pop("image")))) as image:
                            images.append(image.convert("RGB"))
            prompt = get_chat_template(processor, request["messages"], add_generation_prompt=True)
            input_tokens = len(tokenizer.encode(prompt, add_special_tokens=should_add_special_tokens("mllama", processor)))
            remaining = context - input_tokens
            requested = request.get("maximumTokens")
            if remaining < 1 or (requested is not None and requested > remaining):
                emit(error=f"This request exceeds the {context}-token context. Shorten the prompt, history, or reply.")
                continue
            for result in stream_generate(
                model, processor, prompt, image=images or None, max_tokens=min(remaining, requested or 512),
                temperature=0.0, skip_special_tokens=True,
            ):
                if result.text:
                    emit(text=result.text)
            emit(status="done")
        except Exception as error:
            traceback.print_exc()
            emit(error=message_for(error, "Image inference failed. Retry with a smaller image or restart the server."))


def message_for(error, fallback):
    details = str(error).lower()
    if isinstance(error, MemoryError) or any(part in details for part in ("out of memory", "insufficient memory", "memory limit", "failed to allocate")):
        return "Llama vision ran out of memory. Close memory-intensive apps and retry, or choose a smaller vision model."
    return fallback


def main():
    # Preserve a protocol-only stream even if an imported library writes to stdout.
    protocol = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

    def emit(**fields):
        print(json.dumps(fields), file=protocol)

    mode, *args = sys.argv[1:]
    try:
        if mode == "install":
            install(*args, protocol)
        else:
            serve(args[0], int(args[1]), emit)
    except Exception as error:
        traceback.print_exc()
        fallback = (str(error) if mode == "install" and isinstance(error, RuntimeError) else
                    "Could not load Llama vision. Check the MLX-VLM log, verify the model files, and retry.")
        emit(error=message_for(error, fallback))
        sys.exit(1)


if __name__ == "__main__":
    main()
