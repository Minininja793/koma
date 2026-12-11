"""3D .cube LUT parser, vectorized tetrahedral interpolation, and LUT discovery registry."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import numpy as np


@dataclass(frozen=True, slots=True)
class LutInfo:
    """Metadata describing an available 3D LUT film simulation profile."""

    profile_id: str
    name: str
    path: Path
    source: str  # "builtin" | "workspace" | "user"
    size: int


class CubeLUT:
    """Parsed 3D .cube Look-Up Table supporting tetrahedral interpolation."""

    def __init__(
        self,
        table: np.ndarray,
        title: str = "",
        domain_min: tuple[float, float, float] = (0.0, 0.0, 0.0),
        domain_max: tuple[float, float, float] = (1.0, 1.0, 1.0),
    ) -> None:
        if table.ndim != 4 or table.shape[3] != 3 or not (
            table.shape[0] == table.shape[1] == table.shape[2]
        ):
            raise ValueError(f"Expected 3D LUT table shape (N, N, N, 3), got {table.shape}.")
        self.table: np.ndarray = np.ascontiguousarray(table, dtype=np.float32)
        self.size: int = int(table.shape[0])
        self.title: str = title
        self.domain_min: np.ndarray = np.array(domain_min, dtype=np.float32)
        self.domain_max: np.ndarray = np.array(domain_max, dtype=np.float32)

    @classmethod
    def from_file(cls, path: str | Path) -> CubeLUT:
        """Parse a standard Adobe/Resolve `.cube` 3D LUT file."""
        lut_path = Path(path)
        title = lut_path.stem
        size: int | None = None
        domain_min = (0.0, 0.0, 0.0)
        domain_max = (1.0, 1.0, 1.0)
        rows: list[tuple[float, float, float]] = []

        with lut_path.open("r", encoding="utf-8", errors="replace") as f:
            for raw_line in f:
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                upper = line.upper()
                if upper.startswith("TITLE"):
                    parts = line.split(None, 1)
                    if len(parts) == 2:
                        title = parts[1].strip().strip('"').strip("'")
                    continue
                if upper.startswith("LUT_3D_SIZE"):
                    size = int(line.split()[1])
                    continue
                if upper.startswith("LUT_1D_SIZE"):
                    raise ValueError("1D .cube LUTs are not supported; expected LUT_3D_SIZE.")
                if upper.startswith("DOMAIN_MIN"):
                    vals = [float(v) for v in line.split()[1:4]]
                    domain_min = (vals[0], vals[1], vals[2])
                    continue
                if upper.startswith("DOMAIN_MAX"):
                    vals = [float(v) for v in line.split()[1:4]]
                    domain_max = (vals[0], vals[1], vals[2])
                    continue
                parts = line.split()
                if len(parts) >= 3:
                    rows.append((float(parts[0]), float(parts[1]), float(parts[2])))

        if size is None:
            raise ValueError(f"Missing LUT_3D_SIZE directive in {lut_path}.")
        expected = size**3
        if len(rows) != expected:
            raise ValueError(
                f"Expected {expected} entries for size {size} LUT in {lut_path}, found {len(rows)}."
            )

        # In .cube format, R varies fastest, then G, then B:
        # Reshape (B, G, R, 3) then transpose to (R, G, B, 3).
        arr = np.asarray(rows, dtype=np.float32).reshape((size, size, size, 3))
        table_rgb = np.transpose(arr, (2, 1, 0, 3)).copy()
        return cls(table=table_rgb, title=title, domain_min=domain_min, domain_max=domain_max)

    def to_file(self, path: str | Path) -> None:
        """Write this 3D LUT in standard `.cube` format (R varies fastest, then G, then B)."""
        out_path = Path(path)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        # Transpose (R, G, B, 3) -> (B, G, R, 3) and flatten
        flat = np.transpose(self.table, (2, 1, 0, 3)).reshape((-1, 3))
        lines = [
            f'TITLE "{self.title}"',
            f"LUT_3D_SIZE {self.size}",
            f"DOMAIN_MIN {self.domain_min[0]:.6f} {self.domain_min[1]:.6f} {self.domain_min[2]:.6f}",
            f"DOMAIN_MAX {self.domain_max[0]:.6f} {self.domain_max[1]:.6f} {self.domain_max[2]:.6f}",
            "",
        ]
        lines.extend(f"{r:.6f} {g:.6f} {b:.6f}" for r, g, b in flat)
        out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def apply(self, rgb: np.ndarray, strength: float = 1.0) -> np.ndarray:
        """Apply this 3D LUT via exact tetrahedral interpolation on a [0, 1] float32 image."""
        if strength <= 0.0:
            return rgb.astype(np.float32, copy=False)

        src = np.asarray(rgb, dtype=np.float32)
        orig_shape = src.shape
        pixels = src.reshape((-1, 3))

        denom = np.maximum(self.domain_max - self.domain_min, np.float32(1e-7))
        norm = np.clip((pixels - self.domain_min) / denom, 0.0, 1.0)

        scale = np.float32(self.size - 1)
        coords = norm * scale

        r0 = np.floor(coords[:, 0]).astype(np.int32)
        g0 = np.floor(coords[:, 1]).astype(np.int32)
        b0 = np.floor(coords[:, 2]).astype(np.int32)

        max_idx = self.size - 1
        r1 = np.minimum(r0 + 1, max_idx)
        g1 = np.minimum(g0 + 1, max_idx)
        b1 = np.minimum(b0 + 1, max_idx)

        fr = (coords[:, 0] - r0).astype(np.float32)[:, np.newaxis]
        fg = (coords[:, 1] - g0).astype(np.float32)[:, np.newaxis]
        fb = (coords[:, 2] - b0).astype(np.float32)[:, np.newaxis]

        t = self.table
        c000 = t[r0, g0, b0]
        c111 = t[r1, g1, b1]

        out = np.empty_like(pixels, dtype=np.float32)

        # Partition unit cube into 6 mutually exclusive tetrahedra
        fr_1d = fr[:, 0]
        fg_1d = fg[:, 0]
        fb_1d = fb[:, 0]

        m1 = (fr_1d >= fg_1d) & (fg_1d >= fb_1d)
        m2 = (fr_1d >= fb_1d) & (fb_1d > fg_1d)
        m3 = (fb_1d > fr_1d) & (fr_1d >= fg_1d)
        m4 = (fg_1d > fr_1d) & (fr_1d >= fb_1d)
        m5 = (fg_1d >= fb_1d) & (fb_1d > fr_1d)
        m6 = (fb_1d > fg_1d) & (fg_1d > fr_1d)

        if np.any(m1):
            c100 = t[r1[m1], g0[m1], b0[m1]]
            c110 = t[r1[m1], g1[m1], b0[m1]]
            out[m1] = (
                c000[m1]
                + (c100 - c000[m1]) * fr[m1]
                + (c110 - c100) * fg[m1]
                + (c111[m1] - c110) * fb[m1]
            )
        if np.any(m2):
            c100 = t[r1[m2], g0[m2], b0[m2]]
            c101 = t[r1[m2], g0[m2], b1[m2]]
            out[m2] = (
                c000[m2]
                + (c100 - c000[m2]) * fr[m2]
                + (c111[m2] - c101) * fg[m2]
                + (c101 - c100) * fb[m2]
            )
        if np.any(m3):
            c001 = t[r0[m3], g0[m3], b1[m3]]
            c101 = t[r1[m3], g0[m3], b1[m3]]
            out[m3] = (
                c000[m3]
                + (c101 - c001) * fr[m3]
                + (c111[m3] - c101) * fg[m3]
                + (c001 - c000[m3]) * fb[m3]
            )
        if np.any(m4):
            c010 = t[r0[m4], g1[m4], b0[m4]]
            c110 = t[r1[m4], g1[m4], b0[m4]]
            out[m4] = (
                c000[m4]
                + (c110 - c010) * fr[m4]
                + (c010 - c000[m4]) * fg[m4]
                + (c111[m4] - c110) * fb[m4]
            )
        if np.any(m5):
            c010 = t[r0[m5], g1[m5], b0[m5]]
            c011 = t[r0[m5], g1[m5], b1[m5]]
            out[m5] = (
                c000[m5]
                + (c111[m5] - c011) * fr[m5]
                + (c010 - c000[m5]) * fg[m5]
                + (c011 - c010) * fb[m5]
            )
        if np.any(m6):
            c001 = t[r0[m6], g0[m6], b1[m6]]
            c011 = t[r0[m6], g1[m6], b1[m6]]
            out[m6] = (
                c000[m6]
                + (c111[m6] - c011) * fr[m6]
                + (c011 - c001) * fg[m6]
                + (c001 - c000[m6]) * fb[m6]
            )

        out = out.reshape(orig_shape)
        if strength < 1.0:
            alpha = np.float32(np.clip(strength, 0.0, 1.0))
            out = src * (np.float32(1.0) - alpha) + out * alpha
        return out.astype(np.float32, copy=False)


def default_builtin_luts_dir() -> Path:
    """Locate the project's built-in `assets/luts/` directory."""
    # src/koma/engine/lut.py -> project root is parents[3]
    project_root = Path(__file__).resolve().parents[3]
    return project_root / "assets" / "luts"


class LutRegistry:
    """Discovers and caches built-in, workspace, and user `.cube` 3D LUTs."""

    def __init__(self, extra_dirs: list[Path] | None = None) -> None:
        self._extra_dirs = list(extra_dirs or [])
        self._cache: dict[str, CubeLUT] = {}

    def _search_roots(self) -> list[tuple[str, Path]]:
        project_root = Path(__file__).resolve().parents[3]
        roots: list[tuple[str, Path]] = [
            ("builtin", default_builtin_luts_dir()),
            ("workspace", project_root / "luts"),
            ("user", Path.home() / ".config" / "koma" / "luts"),
        ]
        for custom in self._extra_dirs:
            roots.append(("custom", custom))
        return roots

    def list_profiles(self) -> list[LutInfo]:
        """Return discovered LUT profiles (later roots override earlier roots by profile_id)."""
        found: dict[str, LutInfo] = {}
        for source, directory in self._search_roots():
            if not directory.is_dir():
                continue
            for cube_path in sorted(directory.glob("*.cube")):
                profile_id = cube_path.stem.lower()
                title, size = _peek_cube_header(cube_path)
                found[profile_id] = LutInfo(
                    profile_id=profile_id,
                    name=title,
                    path=cube_path,
                    source=source,
                    size=size,
                )
        return sorted(found.values(), key=lambda info: info.profile_id)

    def get(self, profile_id: str) -> CubeLUT:
        """Load and cache a `.cube` LUT by profile_id (or direct file path)."""
        key = profile_id.strip()
        lower = key.lower()
        if lower in self._cache:
            return self._cache[lower]

        direct = Path(key)
        if direct.is_file() and direct.suffix.lower() == ".cube":
            lut = CubeLUT.from_file(direct)
            self._cache[lower] = lut
            return lut

        for info in self.list_profiles():
            if info.profile_id == lower:
                lut = CubeLUT.from_file(info.path)
                self._cache[lower] = lut
                return lut

        available = [p.profile_id for p in self.list_profiles()]
        raise KeyError(
            f"Unknown Film Simulation LUT profile {profile_id!r}. Available: {available}"
        )


def _peek_cube_header(path: Path) -> tuple[str, int]:
    title = path.stem.replace("_", " ").title()
    size = 0
    with path.open("r", encoding="utf-8", errors="replace") as f:
        for _ in range(32):
            raw = f.readline()
            if not raw:
                break
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            upper = line.upper()
            if upper.startswith("TITLE"):
                parts = line.split(None, 1)
                if len(parts) == 2:
                    title = parts[1].strip().strip('"').strip("'")
            elif upper.startswith("LUT_3D_SIZE"):
                size = int(line.split()[1])
                break
    return title, size
