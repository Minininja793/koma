"""Interactive 2D Fujifilm White Balance Shift Pad (Red/Cyan -9..+9, Blue/Amber -9..+9)."""

from __future__ import annotations

from PySide6.QtCore import QPointF, QRectF, Qt, Signal
from PySide6.QtGui import (
    QColor,
    QLinearGradient,
    QMouseEvent,
    QPainter,
    QPaintEvent,
    QPen,
)
from PySide6.QtWidgets import QWidget


class FujiWBGrid(QWidget):
    """Draggable 2D Fujifilm R/B White Balance Shift pad (-9..+9 on both axes)."""

    dragging = Signal(int, int)  # (fuji_wb_r, fuji_wb_b)
    committed = Signal(int, int)  # (fuji_wb_r, fuji_wb_b)

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self._wb_r: int = 0
        self._wb_b: int = 0
        self._is_dragging = False
        self.setMinimumSize(172, 172)
        self.setMaximumHeight(196)
        self.setCursor(Qt.CursorShape.CrossCursor)
        self.setToolTip(
            "Fujifilm 2D White Balance Shift Grid (R: -9..+9, B: -9..+9).\n"
            "Drag right for Red / left for Cyan, up for Blue / down for Amber.\n"
            "Double-click anywhere on the pad to reset to (0, 0)."
        )

    @property
    def wb_shift(self) -> tuple[int, int]:
        return (self._wb_r, self._wb_b)

    def set_shift(self, wb_r: int, wb_b: int) -> None:
        r = max(-9, min(9, int(wb_r)))
        b = max(-9, min(9, int(wb_b)))
        if r != self._wb_r or b != self._wb_b:
            self._wb_r = r
            self._wb_b = b
            self.update()

    def _pad_rect(self) -> QRectF:
        side = min(self.width() - 36, self.height() - 34)
        side = max(side, 80)
        x = (self.width() - side) / 2.0
        y = (self.height() - side) / 2.0 - 2.0
        return QRectF(x, y, side, side)

    def _pos_to_shift(self, pos: QPointF) -> tuple[int, int]:
        pad = self._pad_rect()
        nx = (pos.x() - pad.left()) / max(pad.width(), 1.0)
        ny = (pos.y() - pad.top()) / max(pad.height(), 1.0)
        r = int(round((nx * 2.0 - 1.0) * 9.0))
        b = int(round((1.0 - ny * 2.0) * 9.0))
        return max(-9, min(9, r)), max(-9, min(9, b))

    def _shift_to_pos(self, wb_r: int, wb_b: int) -> QPointF:
        pad = self._pad_rect()
        nx = (wb_r / 9.0 + 1.0) * 0.5
        ny = (1.0 - wb_b / 9.0) * 0.5
        return QPointF(pad.left() + nx * pad.width(), pad.top() + ny * pad.height())

    def mousePressEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton:
            self._is_dragging = True
            r, b = self._pos_to_shift(event.position())
            self._wb_r, self._wb_b = r, b
            self.update()
            self.dragging.emit(r, b)
            event.accept()
            return
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if self._is_dragging:
            r, b = self._pos_to_shift(event.position())
            if r != self._wb_r or b != self._wb_b:
                self._wb_r, self._wb_b = r, b
                self.update()
                self.dragging.emit(r, b)
            event.accept()
            return
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self._is_dragging:
            self._is_dragging = False
            self.committed.emit(self._wb_r, self._wb_b)
            event.accept()
            return
        super().mouseReleaseEvent(event)

    def mouseDoubleClickEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton:
            self._is_dragging = False
            self._wb_r, self._wb_b = 0, 0
            self.update()
            self.committed.emit(0, 0)
            event.accept()
            return
        super().mouseDoubleClickEvent(event)

    def paintEvent(self, event: QPaintEvent) -> None:
        del event
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)

        pad = self._pad_rect()
        painter.fillRect(pad, QColor("#1A1A1A"))

        # Subtle intuitive color wash: Cyan <-> Red horizontally, Blue <-> Amber vertically
        grad_h = QLinearGradient(pad.left(), pad.center().y(), pad.right(), pad.center().y())
        grad_h.setColorAt(0.0, QColor(45, 165, 185, 45))
        grad_h.setColorAt(0.5, QColor(30, 30, 30, 0))
        grad_h.setColorAt(1.0, QColor(215, 75, 65, 50))
        painter.fillRect(pad, grad_h)

        grad_v = QLinearGradient(pad.center().x(), pad.top(), pad.center().x(), pad.bottom())
        grad_v.setColorAt(0.0, QColor(65, 125, 225, 50))
        grad_v.setColorAt(0.5, QColor(30, 30, 30, 0))
        grad_v.setColorAt(1.0, QColor(225, 165, 55, 50))
        painter.fillRect(pad, grad_v)

        # Fine gridlines (-6, -3, 0, +3, +6)
        for step in (-6, -3, 3, 6):
            frac = (step / 9.0 + 1.0) * 0.5
            x = pad.left() + frac * pad.width()
            y = pad.top() + frac * pad.height()
            painter.setPen(QPen(QColor("#2F2F2F"), 1.0))
            painter.drawLine(QPointF(x, pad.top()), QPointF(x, pad.bottom()))
            painter.drawLine(QPointF(pad.left(), y), QPointF(pad.right(), y))

        # Center axes
        painter.setPen(QPen(QColor("#4D4D4D"), 1.0))
        painter.drawLine(
            QPointF(pad.center().x(), pad.top()),
            QPointF(pad.center().x(), pad.bottom()),
        )
        painter.drawLine(
            QPointF(pad.left(), pad.center().y()),
            QPointF(pad.right(), pad.center().y()),
        )

        # Border
        painter.setPen(QPen(QColor("#3E3E3E"), 1.0))
        painter.drawRoundedRect(pad, 3.0, 3.0)

        # Axis labels
        font = painter.font()
        font.setPointSize(9)
        font.setBold(True)
        painter.setFont(font)
        painter.setPen(QColor("#78A8F0"))
        painter.drawText(
            QRectF(pad.left(), pad.top() - 15, pad.width(), 14),
            Qt.AlignmentFlag.AlignCenter,
            "B+",
        )
        painter.setPen(QColor("#E0B060"))
        painter.drawText(
            QRectF(pad.left(), pad.bottom() + 2, pad.width(), 14),
            Qt.AlignmentFlag.AlignCenter,
            "Am (B-)",
        )
        painter.setPen(QColor("#6AC8D6"))
        painter.drawText(
            QRectF(0, pad.center().y() - 7, pad.left() - 3, 14),
            Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter,
            "Cy",
        )
        painter.setPen(QColor("#E67A72"))
        painter.drawText(
            QRectF(pad.right() + 4, pad.center().y() - 7, self.width() - pad.right() - 4, 14),
            Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
            "R+",
        )

        # Active shift indicator dot & line from origin
        dot = self._shift_to_pos(self._wb_r, self._wb_b)
        origin = pad.center()
        if self._wb_r != 0 or self._wb_b != 0:
            painter.setPen(QPen(QColor("#2E9E6F"), 1.3, Qt.PenStyle.DashLine))
            painter.drawLine(origin, dot)

        painter.setPen(QPen(QColor("#FFFFFF"), 1.8))
        painter.setBrush(QColor("#2E9E6F") if (self._wb_r or self._wb_b) else QColor("#555555"))
        painter.drawEllipse(dot, 5.5, 5.5)

        # Numeric readout in top-right corner of widget
        font.setBold(False)
        painter.setFont(font)
        painter.setPen(QColor("#B8B8B8"))
        r_str = f"R{self._wb_r:+d}" if self._wb_r != 0 else "R0"
        b_str = f"B{self._wb_b:+d}" if self._wb_b != 0 else "B0"
        painter.drawText(
            QRectF(pad.left() + 4, pad.top() + 3, pad.width() - 8, 14),
            Qt.AlignmentFlag.AlignRight,
            f"{r_str}  {b_str}",
        )
