"""Live RGB + Luminance histogram widget with shadow/highlight clipping indicators."""

from __future__ import annotations

import math

from PySide6.QtCore import QPointF, QRectF, Qt, Signal
from PySide6.QtGui import QColor, QMouseEvent, QPainter, QPainterPath, QPaintEvent, QPen
from PySide6.QtWidgets import QWidget

from koma.engine.analysis import PhotoAnalysis


class HistogramWidget(QWidget):
    """Paints a live RGB + Luminance histogram with clickable clipping warning triangles."""

    clipping_toggle_requested = Signal()

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self._analysis: PhotoAnalysis | None = None
        self._clipping_active = False
        self.setMinimumHeight(104)
        self.setMaximumHeight(112)
        self.setToolTip(
            "Live RGB & Luminance Histogram.\n"
            "Click the top-left (shadows) or top-right (highlights) corner triangles "
            "(or press J) to toggle the clipping overlay."
        )

    def set_analysis(self, analysis: PhotoAnalysis | None) -> None:
        self._analysis = analysis
        self.update()

    def set_clipping_active(self, active: bool) -> None:
        self._clipping_active = active
        self.update()

    def mousePressEvent(self, event: QMouseEvent) -> None:
        pos = event.position()
        # Top-left or top-right corner hitboxes toggle clipping overlay
        if pos.y() <= 24 and (pos.x() <= 28 or pos.x() >= self.width() - 28):
            self.clipping_toggle_requested.emit()
            event.accept()
            return
        super().mousePressEvent(event)

    def paintEvent(self, event: QPaintEvent) -> None:
        del event
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)

        rect = QRectF(self.rect()).adjusted(0.5, 0.5, -0.5, -0.5)
        painter.fillRect(rect, QColor("#181818"))
        painter.setPen(QPen(QColor("#323232"), 1.0))
        painter.drawRoundedRect(rect, 4.0, 4.0)

        plot = rect.adjusted(6.0, 18.0, -6.0, -18.0)

        # Subtle vertical tonal zone dividers (Blacks / Shadows / Exposure / Highlights / Whites)
        painter.setPen(QPen(QColor("#262626"), 1.0))
        for frac in (0.2, 0.4, 0.6, 0.8):
            x = plot.left() + plot.width() * frac
            painter.drawLine(QPointF(x, plot.top()), QPointF(x, plot.bottom()))

        if self._analysis is None:
            painter.setPen(QColor("#6E6E6E"))
            painter.drawText(rect, Qt.AlignmentFlag.AlignCenter, "No histogram")
            return

        a = self._analysis
        # Ignore extreme 0 and 255 spikes when normalizing peak so midtones stay readable
        interior_max = max(
            max(a.histogram_r[2:254], default=1),
            max(a.histogram_g[2:254], default=1),
            max(a.histogram_b[2:254], default=1),
            max(a.histogram_luma[2:254], default=1),
            1,
        )
        norm_denom = math.sqrt(float(interior_max)) * 1.08

        def _draw_channel(bins: list[int], fill: QColor, stroke: QColor) -> None:
            path = QPainterPath()
            path.moveTo(plot.left(), plot.bottom())
            for i, count in enumerate(bins):
                x = plot.left() + (i / 255.0) * plot.width()
                norm = min(1.0, math.sqrt(float(max(count, 0))) / norm_denom)
                y = plot.bottom() - norm * plot.height()
                path.lineTo(x, y)
            path.lineTo(plot.right(), plot.bottom())
            path.closeSubpath()
            painter.fillPath(path, fill)
            painter.setPen(QPen(stroke, 1.0))
            painter.drawPath(path)

        painter.setCompositionMode(QPainter.CompositionMode.CompositionMode_Plus)
        _draw_channel(a.histogram_r, QColor(220, 65, 65, 95), QColor(235, 95, 95, 165))
        _draw_channel(a.histogram_g, QColor(65, 200, 105, 95), QColor(95, 225, 130, 165))
        _draw_channel(a.histogram_b, QColor(70, 130, 235, 95), QColor(105, 165, 250, 165))
        painter.setCompositionMode(QPainter.CompositionMode.CompositionMode_SourceOver)

        # Crisp luminance trace on top
        luma_path = QPainterPath()
        for i, count in enumerate(a.histogram_luma):
            x = plot.left() + (i / 255.0) * plot.width()
            norm = min(1.0, math.sqrt(float(max(count, 0))) / norm_denom)
            y = plot.bottom() - norm * plot.height()
            if i == 0:
                luma_path.moveTo(x, y)
            else:
                luma_path.lineTo(x, y)
        painter.setPen(QPen(QColor(225, 225, 225, 150), 1.1))
        painter.drawPath(luma_path)

        # Shadow & Highlight clipping indicator triangles
        shadow_warn = a.shadow_clip_pct >= 0.1
        hi_warn = a.highlight_clip_pct >= 0.1

        shadow_tri = QPainterPath()
        shadow_tri.moveTo(8, 13)
        shadow_tri.lineTo(14, 5)
        shadow_tri.lineTo(20, 13)
        shadow_tri.closeSubpath()
        painter.fillPath(
            shadow_tri,
            QColor("#2F88FF") if shadow_warn else QColor("#3A3A3A"),
        )
        if self._clipping_active:
            painter.setPen(QPen(QColor("#FFFFFF"), 1.0))
            painter.drawPath(shadow_tri)

        hi_tri = QPainterPath()
        rx = rect.right() - 8
        hi_tri.moveTo(rx, 13)
        hi_tri.lineTo(rx - 6, 5)
        hi_tri.lineTo(rx - 12, 13)
        hi_tri.closeSubpath()
        painter.fillPath(
            hi_tri,
            QColor("#FF4545") if hi_warn else QColor("#3A3A3A"),
        )
        if self._clipping_active:
            painter.setPen(QPen(QColor("#FFFFFF"), 1.0))
            painter.drawPath(hi_tri)

        # Bottom micro stats row
        painter.setPen(QColor("#8F8F8F"))
        font = painter.font()
        font.setPointSize(9)
        painter.setFont(font)
        stats_text = (
            f"Shd clip {a.shadow_clip_pct:.1f}%   •   "
            f"DR {a.dynamic_range_span * 100:.0f}%   •   "
            f"Hi clip {a.highlight_clip_pct:.1f}%"
        )
        painter.drawText(
            QRectF(rect.left() + 6, rect.bottom() - 16, rect.width() - 12, 15),
            Qt.AlignmentFlag.AlignCenter,
            stats_text,
        )
