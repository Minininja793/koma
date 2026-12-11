"""Lightroom-style precision slider with plain-English tooltips, drag/commit signals, and double-click reset."""

from __future__ import annotations

from PySide6.QtCore import Qt, Signal
from PySide6.QtGui import QMouseEvent
from PySide6.QtWidgets import QHBoxLayout, QLabel, QLineEdit, QSlider, QVBoxLayout, QWidget


class _ResettableSlider(QSlider):
    double_clicked = Signal()

    def mouseDoubleClickEvent(self, event: QMouseEvent) -> None:
        self.double_clicked.emit()
        event.accept()


class _ResettableLabel(QLabel):
    double_clicked = Signal()

    def mouseDoubleClickEvent(self, event: QMouseEvent) -> None:
        self.double_clicked.emit()
        event.accept()


class LabeledSlider(QWidget):
    """Labeled float/int edit slider emitting `dragging(float)` during movement and `committed(float)` on release."""

    dragging = Signal(float)
    committed = Signal(float)

    def __init__(
        self,
        label: str,
        *,
        minimum: float,
        maximum: float,
        default: float = 0.0,
        step: float = 1.0,
        decimals: int = 0,
        suffix: str = "",
        signed: bool = True,
        tooltip: str = "",
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self._min = float(minimum)
        self._max = float(maximum)
        self._default = float(default)
        self._step = float(step)
        self._decimals = int(decimals)
        self._suffix = suffix
        self._signed = signed
        self._value = float(default)
        self._is_dragging = False
        self._updating = False

        steps_count = max(1, int(round((self._max - self._min) / self._step)))
        self._steps_count = steps_count

        root = QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(3)

        top_row = QHBoxLayout()
        top_row.setContentsMargins(0, 0, 0, 0)
        top_row.setSpacing(6)

        self._label = _ResettableLabel(label, self)
        self._label.double_clicked.connect(self.reset_to_default)
        top_row.addWidget(self._label, 1)

        self._value_edit = QLineEdit(self)
        self._value_edit.setFixedWidth(58)
        self._value_edit.setAlignment(Qt.AlignmentFlag.AlignRight)
        self._value_edit.setStyleSheet(
            "QLineEdit { background: transparent; border: 1px solid transparent; padding: 1px 4px; color: #C8C8C8; }"
            "QLineEdit:focus { background: #1B1B1B; border: 1px solid #2E9E6F; color: #FFFFFF; }"
        )
        self._value_edit.editingFinished.connect(self._on_text_committed)
        top_row.addWidget(self._value_edit)

        root.addLayout(top_row)

        self._slider = _ResettableSlider(Qt.Orientation.Horizontal, self)
        self._slider.setRange(0, self._steps_count)
        self._slider.setSingleStep(1)
        self._slider.setPageStep(max(1, self._steps_count // 10))
        self._slider.sliderPressed.connect(self._on_slider_pressed)
        self._slider.valueChanged.connect(self._on_slider_changed)
        self._slider.sliderReleased.connect(self._on_slider_released)
        self._slider.double_clicked.connect(self.reset_to_default)
        root.addWidget(self._slider)

        if tooltip:
            full_tip = f"{tooltip}\n(Double-click label or slider to reset)"
            self.setToolTip(full_tip)
            self._label.setToolTip(full_tip)
            self._slider.setToolTip(full_tip)
            self._value_edit.setToolTip(full_tip)

        self.set_value(default)

    def _value_to_tick(self, value: float) -> int:
        clamped = max(self._min, min(self._max, value))
        frac = (clamped - self._min) / max(self._max - self._min, 1e-9)
        return int(round(frac * self._steps_count))

    def _tick_to_value(self, tick: int) -> float:
        raw = self._min + (tick / float(self._steps_count)) * (self._max - self._min)
        snapped = round(raw / self._step) * self._step
        return round(max(self._min, min(self._max, snapped)), self._decimals)

    def _format_value(self, value: float) -> str:
        if abs(value) < (10 ** -(self._decimals + 2)):
            value = 0.0
        sign = "+" if (self._signed and value > 0) else ""
        if self._decimals == 0:
            return f"{sign}{int(round(value))}{self._suffix}"
        return f"{sign}{value:.{self._decimals}f}{self._suffix}"

    @property
    def value(self) -> float:
        return self._value

    def set_value(self, value: float) -> None:
        clamped = round(max(self._min, min(self._max, float(value))), self._decimals)
        self._value = clamped
        self._updating = True
        try:
            self._slider.setValue(self._value_to_tick(clamped))
            self._value_edit.setText(self._format_value(clamped))
        finally:
            self._updating = False

    def reset_to_default(self) -> None:
        if abs(self._value - self._default) < 1e-7:
            return
        self.set_value(self._default)
        self.committed.emit(self._value)

    def _on_slider_pressed(self) -> None:
        self._is_dragging = True

    def _on_slider_changed(self, tick: int) -> None:
        if self._updating:
            return
        val = self._tick_to_value(tick)
        self._value = val
        self._value_edit.setText(self._format_value(val))
        if self._is_dragging:
            self.dragging.emit(val)
        else:
            # Click on groove or keyboard step commits immediately
            self.committed.emit(val)

    def _on_slider_released(self) -> None:
        self._is_dragging = False
        self.committed.emit(self._value)

    def _on_text_committed(self) -> None:
        if self._updating:
            return
        raw = self._value_edit.text().strip()
        if self._suffix and raw.endswith(self._suffix):
            raw = raw[: -len(self._suffix)].strip()
        try:
            parsed = float(raw)
        except ValueError:
            self._value_edit.setText(self._format_value(self._value))
            return
        clamped = round(max(self._min, min(self._max, parsed)), self._decimals)
        self.set_value(clamped)
        self.committed.emit(self._value)
