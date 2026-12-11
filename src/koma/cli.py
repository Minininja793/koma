"""Minimal headless CLI (`koma-cli`) for inspecting, analyzing, rendering, and exporting photos."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Literal

from PIL import Image

from koma.engine.color_space import OutputColorSpace, get_icc_profile_bytes
from koma.engine.cpu_backend import CpuNumpyBackend
from koma.engine.exporter import ExportOptions, export_photo
from koma.engine.fuji_exif import read_photo_metadata
from koma.engine.lut import LutRegistry
from koma.models.metadata import recipe_from_camera_metadata
from koma.models.recipe import EditRecipe
from koma.storage.sidecar import SidecarStore


def _build_recipe(
    photo_path: Path,
    args: argparse.Namespace,
    store: SidecarStore,
) -> EditRecipe:
    if getattr(args, "apply_camera_baseline", False):
        meta = read_photo_metadata(photo_path)
        recipe = recipe_from_camera_metadata(meta)
    else:
        recipe = store.load_sidecar(photo_path).active_recipe

    patch: dict = {}
    if getattr(args, "profile", None):
        patch["film_sim"] = {"profile_id": args.profile, "strength": getattr(args, "profile_strength", 1.0)}
    light_patch: dict = {}
    for field in ("exposure", "contrast", "highlights", "shadows", "whites", "blacks"):
        val = getattr(args, field, None)
        if val is not None:
            light_patch[field] = val
    if light_patch:
        patch["light"] = light_patch

    wb_patch: dict = {}
    if getattr(args, "temp_shift", None) is not None:
        wb_patch["temp_shift"] = args.temp_shift
    if getattr(args, "tint", None) is not None:
        wb_patch["tint"] = args.tint
    if getattr(args, "wb_r", None) is not None:
        wb_patch["fuji_wb_r"] = args.wb_r
    if getattr(args, "wb_b", None) is not None:
        wb_patch["fuji_wb_b"] = args.wb_b
    if wb_patch:
        patch["white_balance"] = wb_patch

    color_patch: dict = {}
    if getattr(args, "color_chrome", None) is not None:
        color_patch["color_chrome"] = args.color_chrome
    if getattr(args, "vibrance", None) is not None:
        color_patch["vibrance"] = args.vibrance
    if getattr(args, "saturation", None) is not None:
        color_patch["saturation"] = args.saturation
    if color_patch:
        patch["color"] = color_patch

    detail_patch: dict = {}
    if getattr(args, "grain", None) is not None:
        detail_patch["grain_strength"] = args.grain
    if getattr(args, "clarity", None) is not None:
        detail_patch["clarity"] = args.clarity
    if getattr(args, "sharpening", None) is not None:
        detail_patch["sharpening"] = args.sharpening
    if detail_patch:
        patch["detail"] = detail_patch

    if patch:
        recipe = recipe.apply_patch(patch)
    return recipe


def _add_recipe_flags(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--apply-camera-baseline", action="store_true", help="Initialize recipe from Fujifilm MakerNotes")
    parser.add_argument("--profile", type=str, default=None, help="Film simulation .cube profile ID")
    parser.add_argument("--profile-strength", type=float, default=1.0, help="LUT strength 0.0..1.0")
    parser.add_argument("--exposure", type=float, default=None, help="Exposure offset in EV (-5..+5)")
    parser.add_argument("--contrast", type=float, default=None, help="Contrast (-100..+100)")
    parser.add_argument("--highlights", type=float, default=None, help="Highlights (-100..+100)")
    parser.add_argument("--shadows", type=float, default=None, help="Shadows (-100..+100)")
    parser.add_argument("--whites", type=float, default=None, help="Whites (-100..+100)")
    parser.add_argument("--blacks", type=float, default=None, help="Blacks (-100..+100)")
    parser.add_argument("--temp-shift", type=float, default=None, help="Kelvin WB shift (-4000..+4000)")
    parser.add_argument("--tint", type=float, default=None, help="Green/Magenta tint (-100..+100)")
    parser.add_argument("--wb-r", type=int, default=None, help="Fuji 2D WB shift Red (-9..+9)")
    parser.add_argument("--wb-b", type=int, default=None, help="Fuji 2D WB shift Blue (-9..+9)")
    parser.add_argument("--color-chrome", choices=("off", "weak", "strong"), default=None)
    parser.add_argument("--vibrance", type=float, default=None)
    parser.add_argument("--saturation", type=float, default=None)
    parser.add_argument("--clarity", type=float, default=None)
    parser.add_argument("--sharpening", type=float, default=None)
    parser.add_argument("--grain", type=float, default=None, help="Film grain strength (0..100)")


def _cmd_list(args: argparse.Namespace) -> int:
    store = SidecarStore()
    entries = store.list_folder_photos(args.folder)
    if args.json:
        print(json.dumps([e.model_dump(mode="json") for e in entries], indent=2))
        return 0
    if not entries:
        print("No supported photos found.")
        return 0
    for e in entries:
        pair = f" [paired: {e.paired_companion}]" if e.paired_companion else ""
        edited = " *edited*" if e.is_edited else ""
        props = f" ({e.pending_proposal_count} proposals)" if e.pending_proposal_count else ""
        print(
            f"{e.filename:24s} {e.file_type:6s} {e.file_size_bytes / (1024 * 1024):6.2f} MB  "
            f"rating={e.rating} flag={e.flag}{edited}{props}{pair}"
        )
    return 0


def _cmd_inspect(args: argparse.Namespace) -> int:
    photo = Path(args.photo).resolve()
    meta = read_photo_metadata(photo)
    store = SidecarStore()
    sidecar = store.load_sidecar(photo)
    if args.json:
        print(
            json.dumps(
                {
                    "metadata": meta.model_dump(mode="json"),
                    "has_sidecar": store.has_sidecar(photo),
                    "sidecar": sidecar.model_dump(mode="json"),
                },
                indent=2,
            )
        )
        return 0

    print(f"File: {meta.filename} ({meta.file_type}, {meta.width}x{meta.height}, {meta.file_size_bytes:,} bytes)")
    cam = " ".join(p for p in (meta.camera_make, meta.camera_model) if p) or "Unknown"
    print(f"Camera: {cam} | Lens: {meta.lens_model or 'Unknown'}")
    print(
        f"Exposure: ISO {meta.iso or '?'} | {meta.shutter_speed or '?'}s | "
        f"f/{meta.aperture or '?'} | {meta.focal_length_mm or '?'}mm | Taken: {meta.date_taken or '?'}"
    )
    if meta.fuji:
        f = meta.fuji
        wb_shift = (
            f"R{f.wb_shift_r:+d} B{f.wb_shift_b:+d}"
            if f.wb_shift_r is not None and f.wb_shift_b is not None
            else "Unknown"
        )
        print(
            f"Fuji MakerNotes: FilmMode={f.film_mode} | DR={f.development_dynamic_range or f.dynamic_range} | "
            f"WB={f.white_balance_mode} ({wb_shift}) | ColorChrome={f.color_chrome_effect} | "
            f"ChromeBlue={f.color_chrome_fx_blue} | Grain={f.grain_roughness}/{f.grain_size}"
        )
    print(
        f"Sidecar: {'saved' if store.has_sidecar(photo) else 'none (neutral default)'} | "
        f"Rating={sidecar.culling.rating} Flag={sidecar.culling.flag} | "
        f"Proposals={len(sidecar.pending_proposals)}"
    )
    return 0


def _cmd_analyze(args: argparse.Namespace) -> int:
    photo = Path(args.photo).resolve()
    store = SidecarStore()
    backend = CpuNumpyBackend()
    recipe = _build_recipe(photo, args, store)
    loaded = backend.load_source(photo, proxy_long_edge=args.proxy)
    preview = backend.render_preview(loaded, recipe, output_color_space=args.color_space)
    analysis = backend.compute_histogram(preview)
    if args.json:
        print(json.dumps(analysis.model_dump(mode="json"), indent=2))
        return 0
    print(f"Analyzed {photo.name} ({analysis.width}x{analysis.height})")
    print(
        f"Luminance: mean={analysis.mean_luminance:.3f} median={analysis.median_luminance:.3f} "
        f"std={analysis.std_luminance:.3f}"
    )
    print(
        f"Clipping: shadows={analysis.shadow_clip_pct:.2f}% | highlights={analysis.highlight_clip_pct:.2f}% | "
        f"DR span (p01..p99)={analysis.dynamic_range_p01:.3f}..{analysis.dynamic_range_p99:.3f} "
        f"({analysis.dynamic_range_span:.3f})"
    )
    print(f"Mean saturation: {analysis.mean_saturation:.3f}")
    palette = ", ".join(f"{c.hex} ({c.proportion * 100:.1f}%)" for c in analysis.dominant_colors)
    print(f"Dominant colors: {palette}")
    return 0


def _cmd_render(args: argparse.Namespace) -> int:
    photo = Path(args.photo).resolve()
    out = Path(args.output).resolve()
    if photo == out:
        raise ValueError("Refusing to overwrite original source image file.")
    store = SidecarStore()
    backend = CpuNumpyBackend()
    recipe = _build_recipe(photo, args, store)
    loaded = backend.load_source(photo, proxy_long_edge=args.proxy)
    color_space: OutputColorSpace = args.color_space
    rgb_u8 = backend.render_preview(loaded, recipe, output_color_space=color_space)
    out.parent.mkdir(parents=True, exist_ok=True)
    icc = get_icc_profile_bytes(color_space)
    save_kwargs: dict = {}
    if icc:
        save_kwargs["icc_profile"] = icc
    if out.suffix.lower() in {".jpg", ".jpeg"}:
        save_kwargs["quality"] = 90
    Image.fromarray(rgb_u8, mode="RGB").save(out, **save_kwargs)
    print(f"Rendered {photo.name} -> {out} ({rgb_u8.shape[1]}x{rgb_u8.shape[0]}, {color_space})")
    return 0


def _cmd_export(args: argparse.Namespace) -> int:
    photo = Path(args.photo).resolve()
    out = Path(args.output).resolve()
    store = SidecarStore()
    backend = CpuNumpyBackend()
    recipe = _build_recipe(photo, args, store)
    fmt: Literal["jpeg", "png", "tiff"] = args.format
    if fmt is None:
        ext = out.suffix.lower()
        if ext == ".png":
            fmt = "png"
        elif ext in {".tif", ".tiff"}:
            fmt = "tiff"
        else:
            fmt = "jpeg"

    opts = ExportOptions(
        format=fmt,
        quality=args.quality,
        bit_depth=args.bit_depth,
        color_space=args.color_space,
        max_long_edge=args.max_edge,
        preserve_exif=not args.no_exif,
        overwrite=args.overwrite,
    )
    res = export_photo(photo, out, recipe, backend=backend, options=opts)
    if args.json:
        print(json.dumps(res.model_dump(mode="json"), indent=2))
    else:
        print(
            f"Exported {photo.name} -> {res.output_path} "
            f"({res.width}x{res.height}, {res.format.upper()} {res.bit_depth}-bit, "
            f"{res.color_space}, {res.file_size_bytes:,} bytes, "
            f"icc={res.icc_embedded}, exif={res.exif_preserved})"
        )
    return 0


def _cmd_profiles(args: argparse.Namespace) -> int:
    reg = LutRegistry()
    profiles = reg.list_profiles()
    if args.json:
        print(
            json.dumps(
                [
                    {
                        "profile_id": p.profile_id,
                        "name": p.name,
                        "source": p.source,
                        "size": p.size,
                        "path": str(p.path),
                    }
                    for p in profiles
                ],
                indent=2,
            )
        )
        return 0
    for p in profiles:
        print(f"{p.profile_id:16s} {p.name:24s} {p.size}x{p.size}x{p.size}  [{p.source}]")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="koma-cli", description="Koma headless photo studio CLI")
    sub = parser.add_subparsers(dest="command", required=True)

    p_list = sub.add_parser("list", help="List photos in a folder with RAW+JPEG pairing and sidecar status")
    p_list.add_argument("folder", type=str)
    p_list.add_argument("--json", action="store_true")
    p_list.set_defaults(func=_cmd_list)

    p_insp = sub.add_parser("inspect", help="Inspect photo EXIF, Fujifilm MakerNotes, and sidecar state")
    p_insp.add_argument("photo", type=str)
    p_insp.add_argument("--json", action="store_true")
    p_insp.set_defaults(func=_cmd_inspect)

    p_an = sub.add_parser("analyze", help="Compute RGB histogram, clipping stats, and dominant colors")
    p_an.add_argument("photo", type=str)
    p_an.add_argument("--proxy", type=int, default=1600)
    p_an.add_argument("--color-space", choices=("srgb", "display_p3"), default="srgb")
    p_an.add_argument("--json", action="store_true")
    _add_recipe_flags(p_an)
    p_an.set_defaults(func=_cmd_analyze)

    p_ren = sub.add_parser("render", help="Render a fast preview image with optional recipe overrides")
    p_ren.add_argument("photo", type=str)
    p_ren.add_argument("-o", "--output", required=True, type=str)
    p_ren.add_argument("--proxy", type=int, default=1600)
    p_ren.add_argument("--color-space", choices=("srgb", "display_p3"), default="display_p3")
    _add_recipe_flags(p_ren)
    p_ren.set_defaults(func=_cmd_render)

    p_exp = sub.add_parser("export", help="Export a full-resolution JPEG, PNG, or 16-bit TIFF")
    p_exp.add_argument("photo", type=str)
    p_exp.add_argument("-o", "--output", required=True, type=str)
    p_exp.add_argument("--format", choices=("jpeg", "png", "tiff"), default=None)
    p_exp.add_argument("--quality", type=int, default=92)
    p_exp.add_argument("--bit-depth", type=int, choices=(8, 16), default=8)
    p_exp.add_argument("--color-space", choices=("srgb", "display_p3"), default="srgb")
    p_exp.add_argument("--max-edge", type=int, default=None)
    p_exp.add_argument("--no-exif", action="store_true")
    p_exp.add_argument("--overwrite", action="store_true")
    p_exp.add_argument("--json", action="store_true")
    _add_recipe_flags(p_exp)
    p_exp.set_defaults(func=_cmd_export)

    p_prof = sub.add_parser("profiles", help="List available Film Simulation .cube LUT profiles")
    p_prof.add_argument("--json", action="store_true")
    p_prof.set_defaults(func=_cmd_profiles)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
