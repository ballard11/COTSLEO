#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   bash run_sar_pipeline.sh "<S3 scene prefix>" <local_basename>
# Example:
#   bash run_sar_pipeline.sh \
#     "s3://umbra-open-data-catalog/sar-data/tasks/Beet Piler - ND/2f6956bc-934f-4f2f-8f81-f4006635c6df/2023-10-12-03-43-50_UMBRA-05" \
#     beet_piler

PREFIX="${1:-}"
BASENAME="${2:-output}"
if [[ -z "${PREFIX}" ]]; then
  echo "Usage: $0 <S3_PREFIX_TO_SCENE_FOLDER> <local_basename>"
  exit 1
fi

echo "📦 Scene prefix: ${PREFIX}"
echo "📝 Local basename: ${BASENAME}"

# ---- tool checks ------------------------------------------------------------
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing $1"; exit 1; }; }
need aws
need gdalinfo
need gdal_translate
need gdalwarp
need gdal_calc.py

# ---- try to use SICD; else fall back to GEC --------------------------------
SICD="${BASENAME}_SICD.nitf"
GEC="${BASENAME}_GEC.tif"


echo "🔎 Checking for SICD..."
# Capture the listing once to avoid broken-pipe errors with grep -q
LISTING="$(aws s3 ls --no-sign-request "${PREFIX}/")"

# Extract candidate keys (if any)
SICD_KEY="$(printf '%s\n' "$LISTING" | awk '/_SICD\.nitf$/ {print $4; exit}')"
GEC_KEY="$(printf '%s\n' "$LISTING" | awk '/_GEC\.tif$/ {print $4; exit}')"

if [[ -n "$SICD_KEY" ]]; then
  aws s3 cp --no-sign-request "${PREFIX}/${SICD_KEY}" "${SICD}"
  MODE="SICD"
elif [[ -n "$GEC_KEY" ]]; then
  echo "ℹ️ No SICD found. Falling back to GEC GeoTIFF."
  aws s3 cp --no-sign-request "${PREFIX}/${GEC_KEY}" "${GEC}"
  MODE="GEC"
else
  echo "❌ Neither SICD nor GEC found at: ${PREFIX}/"
  exit 1
fi

# ---- processing -------------------------------------------------------------
if [[ "${MODE}" == "SICD" ]]; then
  echo "🔧 Converting SICD (complex) → complex GeoTIFF"
  rm -f "${BASENAME}_complex.tif"
  gdal_translate "${SICD}" "${BASENAME}_complex.tif"

  echo "🔧 Complex → amplitude (|z|)"
  rm -f "${BASENAME}_amp.tif"
  gdal_calc.py -A "${BASENAME}_complex.tif" --A_band=1 \
    --calc="abs(A)" --type=Float32 --outfile="${BASENAME}_amp.tif" --overwrite

  SRC="${BASENAME}_amp.tif"
else
  echo "✅ Using provided GEC GeoTIFF"
  SRC="${GEC}"
fi


echo "🗺  Reproject → WGS84 (EPSG:4326)"
rm -f "${BASENAME}_wgs84.tif"
gdalwarp -overwrite -t_srs EPSG:4326 -r bilinear -co BIGTIFF=IF_SAFER \
  "${SRC}" "${BASENAME}_wgs84.tif"

echo "🎚  Make 8-bit quicklook (auto-scale)"
rm -f "${BASENAME}_wgs84_8bit.tif"
gdal_translate -ot Byte -scale -co TILED=YES \
  "${BASENAME}_wgs84.tif" "${BASENAME}_wgs84_8bit.tif"




# quicklook PNG (log scale + percentile stretch)
BN="${BASENAME}" python - <<'PY'
import os, numpy as np, rasterio, matplotlib.pyplot as plt
bn = os.environ.get("BN", "output")
with rasterio.open(f"{bn}_wgs84.tif") as src:
    a = src.read(1).astype(np.float32)
    a[a<=0] = np.nan
    img = np.log1p(a)
    vmin, vmax = np.nanpercentile(img, (2,98))
    plt.imshow(img, cmap="gray", vmin=vmin, vmax=vmax); plt.axis("off")
    plt.tight_layout(); plt.savefig(f"{bn}_quicklook.png", dpi=200, bbox_inches="tight")
print("✅ wrote quicklook PNG")
PY

echo "✅ Done. Outputs:"
ls -lh "${BASENAME}"*
