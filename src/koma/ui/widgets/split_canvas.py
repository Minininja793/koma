"""Interactive photo canvas with zoom/pan, hold-\\ & draggable Before/After split, clipping, and crop overlay."""

from __future__ import annotations

from PySide6.QtCore import QPointF, QRectF, Qt, Signal
from PySide6.QtGui import (
    QColor,
    QImage,
    QMouseEvent,
    QPainter,
    QPaintEvent,
    QPen,
    QWheelEvent,
)
from PySide6.QtWidgets import QWidget

CropRect = tuple[float, float, float, float]  # normalized (x, y, w, h)


class SplitCanvas(QWidget):
    """High-DPI Develop canvas supporting zoom/pan, Before/After split, and interactive crop."""

    zoom_changed = Signal(float, bool)  # (zoom_factor, is_fit_mode)
    full_res_needed = Signal()
    crop_changed = Signal(tuple)  # normalized (x, y, w, h) while dragging
    crop_committed = Signal(tuple)  # normalized (x, y, w, h) on release

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setMouseTracking(True)
        self.setFocusPolicy(Qt.FocusPolicy.ClickFocus)
        self.setMinimumSize(320, 240)

        self._after_img: QImage | None = None
        self._before_img: QImage | None = None
        self._before_label = "Before"
        self._after_label = "After"

        self._fit_mode: bool = True
        self._zoom: float = 1.0
        self._pan = QPointF(0.0, 0.0)
        self._is_panning = False
        self._pan_start = QPointF()
        self._pan_origin = QPointF()

        # Before / After states
        self._hold_before = False
        self._split_enabled = False
        self._split_ratio = 0.5
        self._dragging_split = False

        # Crop overlay state
        self._crop_mode = False
        self._crop_rect: CropRect = (0.0, 0.0, 1.0, 1.0)
        self._crop_aspect: float | None = None  # width/height in image pixels, or None for free
        self._crop_drag_handle: str | None = None
        self._crop_drag_start_img = QPointF()
        self._crop_drag_initial: CropRect = (0.0, 0.0, 1.0, 1.0)

        self._status_overlay_text: str = ""
        self._full_res_requested = False

    # ------------------------------------------------------------------
    # Image & Mode Setters
    # ------------------------------------------------------------------
    def set_images(
        self,
        after: QImage | None,
        before: QImage | None = None,
        *,
        before_label: str = "Before",
        after_label: str = "After",
    ) -> None:
        self._after_img = after
        if before is not None:
            self._before_img = before
        self._before_label = before_label
        self._after_label = after_label
        self.update()

    def set_before_image(self, before: QImage | None, label: str = "Before") -> None:
        self._before_img = before
        self._before_label = label
        self.update()

    def clear_images(self, placeholder_text: str = "") -> None:
        self._after_img = None
        self._before_img = None
        self._status_overlay_text = placeholder_text
        self._full_res_requested = False
        self.update()

    def set_status_overlay(self, text: str) -> None:
        self._status_overlay_text = text
        self.update()

    def set_hold_before(self, active: bool) -> None:
        if self._hold_before != active:
            self._hold_before = active
            self.update()

    def set_split_enabled(self, enabled: bool) -> None:
        if self._split_enabled != enabled:
            self._split_enabled = enabled
            self.update()

    def is_split_enabled(self) -> bool:
        return self._split_enabled

    def set_crop_mode(
        self,
        enabled: bool,
        crop_rect: CropRect | None = None,
        aspect_ratio: float | None = None,
    ) -> None:
        self._crop_mode = enabled
        if crop_rect is not None:
            self._crop_rect = crop_rect
        self._crop_aspect = aspect_ratio
        if enabled:
            self.zoom_to_fit()
        self.update()

    def set_crop_aspect(self, aspect_ratio: float | None) -> None:
        self._crop_aspect = aspect_ratio
        if aspect_ratio is not None and self._after_img is not None:
            self._crop_rect = self._fit_aspect_inside_crop(self._crop_rect, aspect_ratio)
            self.crop_committed.emit(self._crop_rect)
        self.update()

    def set_crop_rect(self, crop_rect: CropRect) -> None:
        self._crop_rect = crop_rect
        self.update()

    def is_crop_mode(self) -> bool:
        return self._crop_mode

    def reset_view_for_new_photo(self) -> None:
        self._fit_mode = True
        self._zoom = 1.0
        self._pan = QPointF(0.0, 0.0)
        self._full_res_requested = False
        self.zoom_changed.emit(1.0, True)
        self.update()

    # ------------------------------------------------------------------
    # Zoom & Coordinate Transforms
    # ------------------------------------------------------------------
    def zoom_to_fit(self) -> None:
        self._fit_mode = True
        self._pan = QPointF(0.0, 0.0)
        self.zoom_changed.emit(self._effective_scale(), True)
        self.update()

    def zoom_to_100(self) -> None:
        self._fit_mode = False
        self._zoom = 1.0
        self._pan = QPointF(0.0, 0.0)
        self._maybe_request_full_res()
        self.zoom_changed.emit(1.0, False)
        self.update()

    def toggle_zoom_100(self) -> None:
        if self._fit_mode:
            self.zoom_to_100()
        else:
            self.zoom_to_fit()

    def _fit_scale(self) -> float:
        if self._after_img is None or self._after_img.isNull():
            return 1.0
        pad = 24.0
        avail_w = max(1.0, self.width() - pad * 2.0)
        avail_h = max(1.0, self.height() - pad * 2.0)
        return min(avail_w / max(self._after_img.width(), 1), avail_h / max(self._after_img.height(), 1))

    def _effective_scale(self) -> float:
        return self._fit_scale() if self._fit_mode else self._zoom

    def _image_target_rect(self) -> QRectF:
        if self._after_img is None or self._after_img.isNull():
            return QRectF()
        scale = self._effective_scale()
        w = self._after_img.width() * scale
        h = self._after_img.height() * scale
        cx = self.width() / 2.0 + self._pan.x()
        cy = self.height() / 2.0 + self._pan.y()
        return QRectF(cx - w / 2.0, cy - h / 2.0, w, h)

    def _maybe_request_full_res(self) -> None:
        if not self._fit_mode and self._zoom >= 0.95 and not self._full_res_requested:
            self._full_res_requested = True
            self.full_res_needed.emit()

    # ------------------------------------------------------------------
    # Crop Geometry Helpers
    # ------------------------------------------------------------------
    def _crop_widget_rect(self, img_rect: QRectF) -> QRectF:
        cx, cy, cw, ch = self._crop_rect
        return QRectF(
            img_rect.left() + cx * img_rect.width(),
            img_rect.top() + cy * img_rect.height(),
            cw * img_rect.width(),
            ch * img_rect.height(),
        )

    def _fit_aspect_inside_crop(self, rect: CropRect, aspect_wh: float) -> CropRect:
        if self._after_img is None or self._after_img.height() == 0:
            return rect
        img_aspect = self._after_img.width() / float(self._after_img.height())
        # Target normalized w/h ratio: (nw * img_w) / (nh * img_h) = aspect_wh => nw / nh = aspect_wh / img_aspect
        norm_ratio = aspect_wh / max(img_aspect, 1e-6)
        x, y, w, h = rect
        cx, cy = x + w / 2.0, y + h / 2.0
        if w / max(h, 1e-6) > norm_ratio:
            new_h = h
            new_w = new_h * norm_ratio
        else:
            new_w = w
            new_h = new_w / max(norm_ratio, 1e-6)
        new_w = min(1.0, max(0.05, new_w))
        new_h = min(1.0, max(0.05, new_h))
        nx = max(0.0, min(1.0 - new_w, cx - new_w / 2.0))
        ny = max(0.0, min(1.0 - new_h, cy - new_h / 2.0))
        return (round(nx, 4), round(ny, 4), round(new_w, 4), round(new_h, 4))

    def _hit_crop_handle(self, pos: QPointF, img_rect: QRectF) -> str | None:
        cr = self._crop_widget_rect(img_rect)
        tol = 12.0
        handles = {
            "tl": cr.topLeft(),
            "tr": cr.topRight(),
            "bl": cr.bottomLeft(),
            "br": cr.bottomRight(),
            "t": QPointF(cr.center().x(), cr.top()),
            "b": QPointF(cr.center().x(), cr.bottom()),
            "l": QPointF(cr.left(), cr.center().y()),
            "r": QPointF(cr.right(), cr.center().y()),
        }
        for name, pt in handles.items():
            if ((pt.x() - pos.x()) ** 2 + (pt.y() - pos.y()) ** 2) ** 0.5 <= tol:
                return name
        if cr.contains(pos):
            return "move"
        return None

    # ------------------------------------------------------------------
    # Mouse & Wheel Events
    # ------------------------------------------------------------------
    def wheelEvent(self, event: QWheelEvent) -> None:
        if self._after_img is None or self._crop_mode:
            super().wheelEvent(event)
            return
        delta = event.angleDelta().y()
        if delta == 0:
            return
        old_scale = self._effective_scale()
        factor = 1.15 if delta > 0 else (1.0 / 1.15)
        new_scale = max(0.1, min(6.0, old_scale * factor))

        # Keep point under cursor stationary
        cursor = event.position()
        center = QPointF(self.width() / 2.0, self.height() / 2.0)
        rel = cursor - center - self._pan
        self._fit_mode = False
        self._zoom = new_scale
        self._pan = cursor - center - rel * (new_scale / max(old_scale, 1e-6))

        self._maybe_request_full_res()
        self.zoom_changed.emit(self._zoom, False)
        self.update()
        event.accept()

    def mouseDoubleClickEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton and not self._crop_mode:
            self.toggle_zoom_100()
            event.accept()
            return
        super().mouseDoubleClickEvent(event)

    def mousePressEvent(self, event: QMouseEvent) -> None:
        if event.button() != Qt.MouseButton.LeftButton or self._after_img is None:
            super().mousePressEvent(event)
            return

        pos = event.position()
        img_rect = self._image_target_rect()

        if self._crop_mode:
            handle = self._hit_crop_handle(pos, img_rect)
            if handle is not None:
                self._crop_drag_handle = handle
                self._crop_drag_initial = self._crop_rect
                self._crop_drag_start_img = QPointF(
                    (pos.x() - img_rect.left()) / max(img_rect.width(), 1.0),
                    (pos.y() - img_rect.top()) / max(img_rect.height(), 1.0),
                )
                event.accept()
                return

        if self._split_enabled and not self._hold_before:
            split_x = img_rect.left() + self._split_ratio * img_rect.width()
            if abs(pos.x() - split_x) <= 14.0:
                self._dragging_split = True
                event.accept()
                return

        if not self._fit_mode:
            self._is_panning = True
            self._pan_start = pos
            self._pan_origin = QPointF(self._pan)
            self.setCursor(Qt.CursorShape.ClosedHandCursor)
            event.accept()
            return

        super().mousePressEvent(event)

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        pos = event.position()
        img_rect = self._image_target_rect()

        if self._crop_mode and self._crop_drag_handle is not None and img_rect.width() > 1:
            cur_x = (pos.x() - img_rect.left()) / img_rect.width()
            cur_y = (pos.y() - img_rect.top()) / img_rect.height()
            dx = cur_x - self._crop_drag_start_img.x()
            dy = cur_y - self._crop_drag_start_img.y()
            x, y, w, h = self._crop_drag_initial
            x2, y2 = x + w, y + h
            min_size = 0.05
            handle = self._crop_drag_handle

            if handle == "move":
                nx = max(0.0, min(1.0 - w, x + dx))
                ny = max(0.0, min(1.0 - h, y + dy))
                new_rect = (nx, ny, w, h)
            else:
                if "l" in handle:
                    x = max(0.0, min(x2 - min_size, x + dx))
                if "r" in handle:
                    x2 = min(1.0, max(x + min_size, x2 + dx))
                if "t" in handle:
                    y = max(0.0, min(y2 - min_size, y + dy))
                if "b" in handle:
                    y2 = min(1.0, max(y + min_size, y2 + dy))
                nw, nh = x2 - x, y2 - y
                new_rect = (x, y, nw, nh)
                if self._crop_aspect is not None:
                    new_rect = self._fit_aspect_inside_crop(new_rect, self._crop_aspect)

            self._crop_rect = tuple(round(v, 4) for v in new_rect)  # type: ignore[assignment]
            self.crop_changed.emit(self._crop_rect)
            self.update()
            event.accept()
            return

        if self._dragging_split and img_rect.width() > 1:
            ratio = (pos.x() - img_rect.left()) / img_rect.width()
            self._split_ratio = max(0.02, min(0.98, ratio))
            self.update()
            event.accept()
            return

        if self._is_panning:
            self._pan = self._pan_origin + (pos - self._pan_start)
            self.update()
            event.accept()
            return

        # Hover cursor feedback
        if self._crop_mode and not img_rect.isEmpty():
            hover_handle = self._hit_crop_handle(pos, img_rect)
            if hover_handle in ("tl", "br"):
                self.setCursor(Qt.CursorShape.SizeFDiagCursor)
            elif hover_handle in ("tr", "bl"):
                self.setCursor(Qt.CursorShape.SizeBDiagCursor)
            elif hover_handle in ("l", "r"):
                self.setCursor(Qt.CursorShape.SizeHorCursor)
            elif hover_handle in ("t", "b"):
                self.setCursor(Qt.CursorShape.SizeVerCursor)
            elif hover_handle == "move":
                self.setCursor(Qt.CursorShape.SizeAllCursor)
            else:
                self.setCursor(Qt.CursorShape.ArrowCursor)
        elif self._split_enabled and not img_rect.isEmpty():
            split_x = img_rect.left() + self._split_ratio * img_rect.width()
            if abs(pos.x() - split_x) <= 12.0:
                self.setCursor(Qt.CursorShape.SplitHCursor)
            else:
                self.setCursor(Qt.CursorShape.OpenHandCursor if not self._fit_mode else Qt.CursorShape.ArrowCursor)
        else:
            self.setCursor(Qt.CursorShape.OpenHandCursor if not self._fit_mode else Qt.CursorShape.ArrowCursor)

        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.MouseButton.LeftButton:
            if self._crop_drag_handle is not None:
                self._crop_drag_handle = None
                self.crop_committed.emit(self._crop_rect)
                event.accept()
                return
            if self._dragging_split:
                self._dragging_split = False
                event.accept()
                return
            if self._is_panning:
                self._is_panning = False
                self.setCursor(Qt.CursorShape.OpenHandCursor if not self._fit_mode else Qt.CursorShape.ArrowCursor)
                event.accept()
                return
        super().mouseReleaseEvent(event)

    # ------------------------------------------------------------------
    # Painting
    # ------------------------------------------------------------------
    def paintEvent(self, event: QPaintEvent) -> None:
        del event
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform, True)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)

        painter.fillRect(self.rect(), QColor("#1A1A1A"))

        if self._after_img is None or self._after_img.isNull():
            painter.setPen(QColor("#787878"))
            msg = self._status_overlay_text or "Open a folder or select a photo to begin developing"
            painter.drawText(self.rect(), Qt.AlignmentFlag.AlignCenter, msg)
            return

        img_rect = self._image_target_rect()

        # Draw photo (Before flash, Split curtain, or After)
        if self._hold_before and self._before_img is not None and not self._before_img.isNull():
            painter.drawImage(img_rect, self._before_img)
            self._draw_badge(painter, img_rect.topLeft() + QPointF(10, 10), self._before_label)
        elif (
            self._split_enabled
            and not self._crop_mode
            and self._before_img is not None
            and not self._before_img.isNull()
        ):
            split_x = img_rect.left() + self._split_ratio * img_rect.width()
            left_clip = QRectF(img_rect.left(), img_rect.top(), split_x - img_rect.left(), img_rect.height())
            right_clip = QRectF(split_x, img_rect.top(), img_rect.right() - split_x, img_rect.height())

            painter.save()
            painter.setClipRect(left_clip)
            painter.drawImage(img_rect, self._before_img)
            painter.restore()

            painter.save()
            painter.setClipRect(right_clip)
            painter.drawImage(img_rect, self._after_img)
            painter.restore()

            # Divider line & handle
            painter.setPen(QPen(QColor("#FFFFFF"), 1.6))
            painter.drawLine(QPointF(split_x, img_rect.top()), QPointF(split_x, img_rect.bottom()))
            handle_center = QPointF(split_x, img_rect.center().y())
            painter.setBrush(QColor("#242424"))
            painter.setPen(QPen(QColor("#FFFFFF"), 1.6))
            painter.drawEllipse(handle_center, 11.0, 11.0)
            painter.drawText(
                QRectF(handle_center.x() - 10, handle_center.y() - 8, 20, 16),
                Qt.AlignmentFlag.AlignCenter,
                "↔",
            )

            self._draw_badge(painter, img_rect.topLeft() + QPointF(10, 10), self._before_label)
            self._draw_badge(
                painter,
                QPointF(img_rect.right() - 78, img_rect.top() + 10),
                self._after_label,
            )
        else:
            painter.drawImage(img_rect, self._after_img)

        # Interactive Crop Overlay
        if self._crop_mode:
            cr = self._crop_widget_rect(img_rect)
            dim = QColor(0, 0, 0, 150)
            # Four dimmed bands around the crop rectangle
            painter.fillRect(QRectF(img_rect.left(), img_rect.top(), img_rect.width(), cr.top() - img_rect.top()), dim)
            painter.fillRect(QRectF(img_rect.left(), cr.bottom(), img_rect.width(), img_rect.bottom() - cr.bottom()), dim)
            painter.fillRect(QRectF(img_rect.left(), cr.top(), cr.left() - img_rect.left(), cr.height()), dim)
            painter.fillRect(QRectF(cr.right(), cr.top(), img_rect.right() - cr.right(), cr.height()), dim)

            # Rule of thirds grid
            painter.setPen(QPen(QColor(255, 255, 255, 110), 1.0))
            for frac in (1.0 / 3.0, 2.0 / 3.0):
                x = cr.left() + frac * cr.width()
                y = cr.top() + frac * cr.height()
                painter.drawLine(QPointF(x, cr.top()), QPointF(x, cr.bottom()))
                painter.drawLine(QPointF(cr.left(), y), QPointF(cr.right(), y))

            # Crisp border & corner handles
            painter.setPen(QPen(QColor("#FFFFFF"), 1.6))
            painter.setBrush(Qt.BrushStyle.NoBrush)
            painter.drawRect(cr)

            painter.setBrush(QColor("#2E9E6F"))
            painter.setPen(QPen(QColor("#FFFFFF"), 1.2))
            for pt in (
                cr.topLeft(),
                cr.topRight(),
                cr.bottomLeft(),
                cr.bottomRight(),
                QPointF(cr.center().x(), cr.top()),
                QPointF(cr.center().x(), cr.bottom()),
                QPointF(cr.left(), cr.center().y()),
                QPointF(cr.right(), cr.center().y()),
            ):
                painter.drawRect(QRectF(pt.x() - 4.0, pt.y() - 4.0, 8.0, 8.0))

        # Optional transient status pill (e.g. "Decoding 40MP RAW...")
        if self._status_overlay_text:
            self._draw_badge(
                painter,
                QPointF(self.width() / 2.0 - 90.0, self.height() - 36.0),
                self._status_overlay_text,
                min_width=180.0,
            )

    def _draw_badge(
        self,
        painter: QPainter,
        top_left: QPointF,
        text: str,
        min_width: float = 68.0,
    ) -> None:
        fm = painter.fontMetrics()
        w = max(min_width, float(fm.horizontalAdvance(text) + 18))
        badge_rect = QRectF(top_left.x(), top_left.y(), w, 22.0)
        painter.setPen(QPen(QColor(255, 255, 255, 65), 1.0))
        painter.setBrush(QColor(20, 20, 20, 195))
        painter.drawRoundedRect(badge_rect, 11.0, 11.0)
        painter.setPen(QColor("#F0F0F0"))
        painter.drawText(badge_rect, Qt.AlignmentFlag.AlignCenter, text)
