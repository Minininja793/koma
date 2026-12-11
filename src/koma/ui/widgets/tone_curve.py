"""Interactive RGB Tone Curve widget (Master / R / G / B) with monotonic cubic Hermite spline."""

from __future__ import annotations

from typing import Literal

import numpy as np
from PySide6.QtCore import QPointF, QRectF, Qt, Signal
from PySide6.QtGui import QColor, QMouseEvent, QPainter, QPainterPath, QPaintEvent, QPen
from PySide6.QtWidgets import QHBoxLayout, QPushButton, QVBoxLayout, QWidget

from koma.models.recipe import CurvePoint, ToneCurveSettings

CurveChannel = Literal["master", "r", "g", "b"]

_CHANNEL_COLORS: dict[CurveChannel, QColor] = {
    "master": QColor("#E8E8E8"),
    "r": QColor("#E85D5D"),
    "g": QColor("#52C77A"),
    "b": QColor("#5C99F5"),
}


def _eval_monotonic_spline(points: list[CurvePoint], xs: np.ndarray) -> np.ndarray:
    """Fritsch-Carlson monotonic cubic Hermite spline matching CpuNumpyBackend."""
    pts = sorted(points, key=lambda p: p[0])
    px = np.array([p[0] for p in pts], dtype=np.float32)
    py = np.array([p[1] for p in pts], dtype=np.float32)
    n = len(px)
    if n < 2:
        return xs.copy()
    if n == 2:
        interp_res: np.ndarray = np.clip(np.interp(xs, px, py), 0.0, 1.0).astype(np.float32)
        return interp_res

    h = np.diff(px)
    delta = np.diff(py) / np.maximum(h, 1e-6)
    m = np.zeros(n, dtype=np.float32)
    m[0] = delta[0]
    m[-1] = delta[-1]
    for i in range(1, n - 1):
        if delta[i - 1] * delta[i] <= 0.0:
            m[i] = 0.0
        else:
            w1 = 2.0 * h[i] + h[i - 1]
            w2 = h[i] + 2.0 * h[i - 1]
            m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])

    out = np.empty_like(xs, dtype=np.float32)
    out[xs <= px[0]] = py[0]
    out[xs >= px[-1]] = py[-1]

    for i in range(n - 1):
        mask = (xs >= px[i]) & (xs <= px[i + 1])
        if not np.any(mask):
            continue
        t = (xs[mask] - px[i]) / max(float(h[i]), 1e-6)
        t2 = t * t
        t3 = t2 * t
        h00 = 2.0 * t3 - 3.0 * t2 + 1.0
        h10 = t3 - 2.0 * t2 + t
        h01 = -2.0 * t3 + 3.0 * t2
        h11 = t3 - t2
        out[mask] = h00 * py[i] + h10 * h[i] * m[i] + h01 * py[i + 1] + h11 * h[i] * m[i + 1]

    return np.clip(out, 0.0, 1.0).astype(np.float32)


class _CurveCanvas(QWidget):
    curve_dragging = Signal(list)  # list[CurvePoint]
    curve_committed = Signal(list)  # list[CurvePoint]

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self._points: list[CurvePoint] = [(0.0, 0.0), (1.0, 1.0)]
        self._color: QColor = _CHANNEL_COLORS["master"]
        self._drag_index: int | None = None
        self.setMinimumSize(180, 168)
        self.setMaximumHeight(192)
        self.setToolTip(
            "Tone Curve Editor.\n"
            "Click to add a control point, drag points to shape contrast, "
            "right-click an interior point to remove it."
        )

    def set_state(self, points: list[CurvePoint], color: QColor) -> None:
        self._points = list(points)
        self._color = color
        self._drag_index = None
        self.update()

    def _plot_rect(self) -> QRectF:
        return QRectF(self.rect()).adjusted(10.0, 10.0, -10.0, -10.0)

    def _pt_to_widget(self, pt: CurvePoint) -> QPointF:
        r = self._plot_rect()
        return QPointF(r.left() + pt[0] * r.width(), r.bottom() - pt[1] * r.height())

    def _widget_to_pt(self, pos: QPointF) -> CurvePoint:
        r = self._plot_rect()
        nx = max(0.0, min(1.0, (pos.x() - r.left()) / max(r.width(), 1.0)))
        ny = max(0.0, min(1.0, (r.bottom() - pos.y()) / max(r.height(), 1.0)))
        return (round(nx, 4), round(ny, 4))

    def _hit_test(self, pos: QPointF, radius: float = 10.0) -> int | None:
        best_idx: int | None = None
        best_dist = radius
        for idx, pt in enumerate(self._points):
            wp = self._pt_to_widget(pt)
            dist = ((wp.x() - pos.x()) ** 2 + (wp.y() - pos.y()) ** 2) ** 0.5
            if dist <= best_dist:
                best_dist = dist
                best_idx = idx
        return best_idx

    def mousePressEvent(self, event: QMouseEvent) -> None:
        pos = event.position()
        hit = self._hit_test(pos)

        if event.button() == Qt.MouseButton.RightButton:
            if hit is not None and 0 < hit < len(self._points) - 1:
                self._points.pop(hit)
                self.update()
                self.curve_committed.emit(list(self._points))
                event.accept()
                return
            super().mousePressEvent(event)
            return

        if event.button() == Qt.MouseButton.LeftButton:
            if hit is not None:
                self._drag_index = hit
            else:
                nx, ny = self._widget_to_pt(pos)
                # Ensure distinct x from existing points
                if all(abs(p[0] - nx) > 0.025 for p in self._points):
                    self._points.append((nx, ny))
                    self._points.sort(key=lambda p: p[0])
                    self._drag_index = next(
                        i for i, p in enumerate(self._points) if p == (nx, ny)
                    )
                    self.update()
                    self.curve_dragging.emit(list(self._points))
            event.accept()
            return

        super().mousePressEvent(event)

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if self._drag_index is None:
            super().mouseMoveEvent(event)
            return
        nx, ny = self._widget_to_pt(event.position())
        idx = self._drag_index
        min_gap = 0.02
        if idx == 0:
            x_min = 0.0
            x_max = max(0.0, self._points[1][0] - min_gap)
        elif idx == len(self._points) - 1:
            x_min = min(1.0, self._points[-2][0] + min_gap)
            x_max = 1.0
        else:
            x_min = self._points[idx - 1][0] + min_gap
            x_max = self._points[idx + 1][0] - min_gap

        clamped_x = round(max(x_min, min(x_max, nx)), 4)
        self._points[idx] = (clamped_x, ny)
        self.update()
        self.curve_dragging.emit(list(self._points))
        event.accept()

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self._drag_index is not None:
            self._drag_index = None
            self.curve_committed.emit(list(self._points))
            event.accept()
            return
        super().mouseReleaseEvent(event)

    def paintEvent(self, event: QPaintEvent) -> None:
        del event
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)

        r = self._plot_rect()
        painter.fillRect(r, QColor("#181818"))

        # 4x4 grid
        painter.setPen(QPen(QColor("#2A2A2A"), 1.0))
        for frac in (0.25, 0.5, 0.75):
            x = r.left() + frac * r.width()
            y = r.top() + frac * r.height()
            painter.drawLine(QPointF(x, r.top()), QPointF(x, r.bottom()))
            painter.drawLine(QPointF(r.left(), y), QPointF(r.right(), y))

        # Diagonal reference
        painter.setPen(QPen(QColor("#3A3A3A"), 1.0, Qt.PenStyle.DashLine))
        painter.drawLine(QPointF(r.left(), r.bottom()), QPointF(r.right(), r.top()))

        # Spline path
        xs = np.linspace(0.0, 1.0, 128, dtype=np.float32)
        ys = _eval_monotonic_spline(self._points, xs)
        path = QPainterPath()
        for i in range(len(xs)):
            wp = self._pt_to_widget((float(xs[i]), float(ys[i])))
            if i == 0:
                path.moveTo(wp)
            else:
                path.lineTo(wp)

        painter.setPen(QPen(self._color, 2.0))
        painter.drawPath(path)

        # Control points
        for idx, pt in enumerate(self._points):
            wp = self._pt_to_widget(pt)
            painter.setPen(QPen(QColor("#1A1A1A"), 1.5))
            painter.setBrush(self._color if idx == self._drag_index else QColor("#F0F0F0"))
            painter.drawEllipse(wp, 4.5, 4.5)

        # Border
        painter.setPen(QPen(QColor("#3B3B3B"), 1.0))
        painter.setBrush(Qt.BrushStyle.NoBrush)
        painter.drawRoundedRect(r, 3.0, 3.0)


class ToneCurveWidget(QWidget):
    """Master / R / G / B tone curve editor emitting validated ToneCurveSettings."""

    dragging = Signal(object)  # ToneCurveSettings
    committed = Signal(object)  # ToneCurveSettings

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self._settings = ToneCurveSettings()
        self._channel: CurveChannel = "master"

        root = QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(6)

        row = QHBoxLayout()
        row.setContentsMargins(0, 0, 0, 0)
        row.setSpacing(4)

        self._channel_btns: dict[CurveChannel, QPushButton] = {}
        labels: tuple[tuple[CurveChannel, str], ...] = (
            ("master", "RGB"),
            ("r", "R"),
            ("g", "G"),
            ("b", "B"),
        )
        for ch, text in labels:
            btn = QPushButton(text, self)
            btn.setObjectName("PillButton")
            btn.setCheckable(True)
            btn.setChecked(ch == "master")
            btn.clicked.connect(lambda _checked=False, c=ch: self.set_channel(c))
            row.addWidget(btn)
            self._channel_btns[ch] = btn

        row.addStretch(1)
        reset_btn = QPushButton("Reset Ch", self)
        reset_btn.setObjectName("IconFlatButton")
        reset_btn.setToolTip("Reset the currently selected tone curve channel to a straight line")
        reset_btn.clicked.connect(self.reset_current_channel)
        row.addWidget(reset_btn)
        root.addLayout(row)

        self._canvas = _CurveCanvas(self)
        self._canvas.curve_dragging.connect(self._on_points_dragging)
        self._canvas.curve_committed.connect(self._on_points_committed)
        root.addWidget(self._canvas)

        self._sync_canvas()

    def set_tone_curve(self, curve: ToneCurveSettings) -> None:
        self._settings = curve.model_copy(deep=True)
        self._sync_canvas()

    def set_channel(self, channel: CurveChannel) -> None:
        self._channel = channel
        for ch, btn in self._channel_btns.items():
            btn.setChecked(ch == channel)
        self._sync_canvas()

    def _current_points(self) -> list[CurvePoint]:
        pts = getattr(self._settings, self._channel)
        if pts is None:
            return [(0.0, 0.0), (1.0, 1.0)]
        return list(pts)

    def _sync_canvas(self) -> None:
        self._canvas.set_state(self._current_points(), _CHANNEL_COLORS[self._channel])

    def _updated_settings(self, points: list[CurvePoint]) -> ToneCurveSettings:
        is_linear = len(points) == 2 and all(abs(x - y) < 1e-5 for x, y in points)
        value: list[CurvePoint] | None
        if self._channel == "master":
            value = [(0.0, 0.0), (1.0, 1.0)] if is_linear else list(points)
        else:
            value = None if is_linear else list(points)
        return self._settings.model_copy(update={self._channel: value})

    def _on_points_dragging(self, points: list[CurvePoint]) -> None:
        self._settings = self._updated_settings(points)
        self.dragging.emit(self._settings.model_copy(deep=True))

    def _on_points_committed(self, points: list[CurvePoint]) -> None:
        self._settings = self._updated_settings(points)
        self.committed.emit(self._settings.model_copy(deep=True))

    def reset_current_channel(self) -> None:
        self._settings = self._updated_settings([(0.0, 0.0), (1.0, 1.0)])
        self._sync_canvas()
        self.committed.emit(self._settings.model_copy(deep=True))
