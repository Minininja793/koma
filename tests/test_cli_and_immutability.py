"""End-to-end CLI tests and strict SHA-256 zero-destructive-edit verification on raw/."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import pytest

from koma.cli import main as cli_main

RAW_DIR = Path(__file__).resolve().parents[1] / "raw"


def _hash_directory(folder: Path) -> dict[str, str]:
    hashes: dict[str, str] = {}
    for p in sorted(folder.iterdir()):
        if p.is_file() and not p.name.startswith("."):
            h = hashlib.sha256()
            with p.open("rb") as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(chunk)
            hashes[p.name] = h.hexdigest()
    return hashes


def test_cli_profiles_command(capsys: pytest.CaptureFixture[str]) -> None:
    rc = cli_main(["profiles", "--json"])
    assert rc == 0
    payload = json.loads(capsys.readouterr().out)
    ids = {item["profile_id"] for item in payload}
    assert {"provia", "velvia", "astia", "classic_chrome", "classic_neg", "acros", "eterna"}.issubset(ids)


@pytest.mark.skipif(not (RAW_DIR / "DSCF0475.raf").is_file(), reason="Sample .raf not present")
def test_cli_end_to_end_and_zero_destructive_edits(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    before_hashes = _hash_directory(RAW_DIR)
    assert len(before_hashes) >= 1

    # 1. list
    assert cli_main(["list", str(RAW_DIR), "--json"]) == 0
    listed = json.loads(capsys.readouterr().out)
    by_name = {e["filename"]: e for e in listed}
    assert by_name["DSCF0475.raf"]["paired_companion"] == "DSCF0475.JPG"

    # 2. inspect
    assert cli_main(["inspect", str(RAW_DIR / "DSCF0475.raf"), "--json"]) == 0
    inspected = json.loads(capsys.readouterr().out)
    assert inspected["metadata"]["camera_model"] == "X-E5"
    assert inspected["metadata"]["fuji"]["film_mode"] == "Classic Neg"
    assert inspected["has_sidecar"] is False

    # 3. analyze
    assert cli_main(["analyze", str(RAW_DIR / "DSCF0475.raf"), "--proxy", "600", "--apply-camera-baseline", "--json"]) == 0
    analyzed = json.loads(capsys.readouterr().out)
    assert len(analyzed["histogram_luma"]) == 256
    assert analyzed["width"] > 0

    # 4. render
    preview_out = tmp_path / "preview.jpg"
    assert (
        cli_main(
            [
                "render",
                str(RAW_DIR / "DSCF0475.raf"),
                "-o",
                str(preview_out),
                "--proxy",
                "600",
                "--profile",
                "classic_chrome",
                "--wb-r",
                "2",
                "--wb-b",
                "-2",
            ]
        )
        == 0
    )
    capsys.readouterr()
    assert preview_out.is_file()

    # 5. export
    export_out = tmp_path / "export.png"
    assert (
        cli_main(
            [
                "export",
                str(RAW_DIR / "DSCF0475.JPG"),
                "-o",
                str(export_out),
                "--max-edge",
                "600",
                "--profile",
                "eterna",
                "--json",
            ]
        )
        == 0
    )
    exp_json = json.loads(capsys.readouterr().out)
    assert export_out.is_file()
    assert exp_json["format"] == "png"

    # Zero destructive edits invariant: every file in raw/ has identical SHA-256 & no .koma/ created
    after_hashes = _hash_directory(RAW_DIR)
    assert after_hashes == before_hashes
    assert not (RAW_DIR / ".koma").exists()
