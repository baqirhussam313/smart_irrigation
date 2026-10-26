"""Create backend/.env with freshly generated random secrets.

    python setup_env.py            # creates .env, refuses to overwrite an existing one
    python setup_env.py --force    # replaces it (all old keys stop working)

The secrets are printed nowhere. Read them from .env when you need to paste the
API key into the app.
"""

from __future__ import annotations

import secrets
import sys
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent


def build_env(template: str) -> str:
    """Fill the empty API_KEY and DEVICE_TOKEN lines of the template with random values."""
    lines = []
    for line in template.splitlines():
        if line.startswith(("API_KEY=", "DEVICE_TOKEN=")):
            name = line.split("=", 1)[0]
            line = f"{name}={secrets.token_urlsafe(32)}"
        lines.append(line)
    return "\n".join(lines) + "\n"


def main(argv: list[str], base_dir: Path = BASE_DIR) -> int:
    target = base_dir / ".env"
    if target.exists() and "--force" not in argv:
        print(f"{target} already exists. Use --force to replace it (existing keys will stop working).")
        return 1
    target.write_text(build_env((base_dir / ".env.example").read_text(encoding="utf-8")), encoding="utf-8")
    print(f"Created {target} with new random API_KEY and DEVICE_TOKEN.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
