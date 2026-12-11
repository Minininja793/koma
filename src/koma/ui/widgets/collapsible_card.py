"""Collapsible section card for the unified Develop sidebar."""

from __future__ import annotations

from PySide6.QtCore import Signal
from PySide6.QtWidgets import QFrame, QHBoxLayout, QPushButton, QVBoxLayout, QWidget


class CollapsibleCard(QFrame):
    """Studio card with a clickable header toggle and optional section reset button."""

    reset_requested = Signal()

    def __init__(
        self,
        title: str,
        *,
        expanded: bool = True,
        show_reset: bool = True,
        tooltip: str = "",
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setObjectName("CollapsibleCard")
        self._title = title
        self._expanded = expanded

        root = QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        header_bar = QWidget(self)
        header_layout = QHBoxLayout(header_bar)
        header_layout.setContentsMargins(0, 0, 4, 0)
        header_layout.setSpacing(2)

        self._toggle_btn = QPushButton(self)
        self._toggle_btn.setObjectName("CardHeaderButton")
        self._toggle_btn.setCheckable(True)
        self._toggle_btn.setChecked(expanded)
        if tooltip:
            self._toggle_btn.setToolTip(tooltip)
        self._toggle_btn.clicked.connect(self._on_toggled)
        header_layout.addWidget(self._toggle_btn, 1)

        self._reset_btn: QPushButton | None = None
        if show_reset:
            self._reset_btn = QPushButton("↺", self)
            self._reset_btn.setObjectName("IconFlatButton")
            self._reset_btn.setFixedSize(24, 24)
            self._reset_btn.setToolTip(f"Reset {title} adjustments to default")
            self._reset_btn.clicked.connect(self.reset_requested.emit)
            header_layout.addWidget(self._reset_btn)

        root.addWidget(header_bar)

        self._body = QWidget(self)
        self.body_layout = QVBoxLayout(self._body)
        self.body_layout.setContentsMargins(10, 8, 10, 10)
        self.body_layout.setSpacing(7)
        root.addWidget(self._body)

        self._sync_header_text()
        self._body.setVisible(expanded)

    def _sync_header_text(self) -> None:
        arrow = "▾" if self._expanded else "▸"
        self._toggle_btn.setText(f"{arrow}  {self._title}")

    def _on_toggled(self, checked: bool) -> None:
        self.set_expanded(checked)

    def set_expanded(self, expanded: bool) -> None:
        self._expanded = expanded
        self._toggle_btn.setChecked(expanded)
        self._body.setVisible(expanded)
        self._sync_header_text()

    def is_expanded(self) -> bool:
        return self._expanded
