# Fujifilm Official Film Simulation LUTs

Koma ships **zero synthetic or approximated LUTs**. Instead, Koma's Metal GPU pipeline natively supports Fujifilm's official **F-Log**, **F-Log2**, and **F-Log2C** Film Simulation `.cube` packs (with exact Data Sheet log transfer curves and CIE 1931 D65 Display P3 → F-Gamut / F-Gamut C 3×3 color matrices).

## How to Import Official Fujifilm LUTs

1. Download Fujifilm's free official **F-Log / F-Log2 / F-Log2C LUT** `.zip` pack from Fujifilm's support portal:
   https://fujifilm-x.com/global/support/download/lut/
2. Import it directly into Koma using either:
   - **Koma Studio GUI**: Open Develop view (`D`) → **Film Look** → click **Import Official Fujifilm LUTs…** and select the downloaded `.zip` archive, extracted folder, or `.cube` files.
   - **CLI**:
     ```bash
     koma-cli import-luts ~/Downloads/FLog2_LUT.zip
     ```

Imported `.cube` files are installed to `~/.config/koma/luts/` and discovered automatically by Koma Studio, `koma-cli`, and `koma-mcp`.
