import sys
from pathlib import Path

from config import Settings

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import setup_env  # noqa: E402

BACKEND = Path(__file__).resolve().parents[1]


def _prepare(tmp_path: Path) -> Path:
    (tmp_path / ".env.example").write_text((BACKEND / ".env.example").read_text(encoding="utf-8"), encoding="utf-8")
    return tmp_path


def _read(path: Path) -> dict[str, str]:
    pairs = (line.split("=", 1) for line in path.read_text(encoding="utf-8").splitlines() if "=" in line and not line.startswith("#"))
    return {k: v for k, v in pairs}


def test_example_file_ships_no_ready_secret_values():
    values = _read(BACKEND / ".env.example")
    assert values["API_KEY"] == "" and values["DEVICE_TOKEN"] == ""


def test_generated_env_has_distinct_random_valid_secrets(tmp_path):
    base = _prepare(tmp_path)
    assert setup_env.main([], base) == 0
    env = _read(base / ".env")
    assert len(env["API_KEY"]) >= 32 and len(env["DEVICE_TOKEN"]) >= 32
    assert env["API_KEY"] != env["DEVICE_TOKEN"]
    Settings(api_key=env["API_KEY"], device_token=env["DEVICE_TOKEN"])  # passes the server's own checks

    other = _prepare(tmp_path / "second") if (tmp_path / "second").mkdir() is None else None
    setup_env.main([], other)
    assert _read(other / ".env")["DEVICE_TOKEN"] != env["DEVICE_TOKEN"]


def test_existing_env_is_not_overwritten_without_force(tmp_path, capsys):
    base = _prepare(tmp_path)
    (base / ".env").write_text("API_KEY=keep-me\n", encoding="utf-8")
    assert setup_env.main([], base) == 1
    assert (base / ".env").read_text(encoding="utf-8") == "API_KEY=keep-me\n"
    assert setup_env.main(["--force"], base) == 0
    assert _read(base / ".env")["API_KEY"] != "keep-me"
    assert _read(base / ".env")["API_KEY"] not in capsys.readouterr().out  # secrets are never printed
