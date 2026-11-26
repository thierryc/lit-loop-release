"""Prepare the specialist's Python environment, then hand the session to Terminal."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import venv


def main():
    if sys.version_info < (3, 11):
        sys.exit("Install Python 3.11 or later for Apple silicon, then choose Start again.")
    root, name, code, *packages = sys.argv[1:]
    key = json.dumps([sys.implementation.cache_tag, packages]).encode()
    env = Path(root) / "Python" / hashlib.sha256(key).hexdigest()[:16]
    env.mkdir(mode=0o700, parents=True, exist_ok=True)
    python = env / "bin" / "python"
    ready = env / ".ready"
    with (env / ".setup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (ready.exists() and python.is_file()):
            print("First start of", name)
            print("Python packages:", ", ".join(packages))
            if input("Install these packages in Lit Loop’s Python environment? [y/N] ").lower().strip() not in ("y", "yes"):
                return
            venv.EnvBuilder(with_pip=True).create(env)
            subprocess.run([python, "-I", "-m", "pip", "install", *packages], check=True)
            ready.touch()
    print(f"Loading {name}. Use model at the Python prompt. Enter exit() to unload.", flush=True)
    os.execv(python, [str(python), "-I", "-i", "-c", code])


if __name__ == "__main__":
    main()

