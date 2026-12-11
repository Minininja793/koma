"""Koma PySide6 desktop studio user interface."""

from __future__ import annotations

__all__ = ["main"]


def main() -> int:
    from koma.ui.app import main as _app_main

    return _app_main()
