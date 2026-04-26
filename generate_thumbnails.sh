#!/usr/bin/env bash
# generate_thumbnails.sh — Batch thumbnail generator using GIMP 3.x
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
GIMP="/Applications/GIMP.app/Contents/MacOS/gimp"
BOX="1024x768"
DPI=72
INPUT_DIR="."
OUT_DIR="./thumbnails"

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS] [DIRECTORY]

Generate PNG thumbnails for all images in a directory using GIMP 3.x.
The bounding box is oriented to match each image's aspect ratio: its longer
side aligns with the image's longer side, shorter with shorter. The image is
then scaled uniformly so both dimensions fit within that oriented box.
Output files are written to the output directory with "_thumbnail.png" suffix.

Arguments:
  DIRECTORY         Directory to scan (default: current directory)

Options:
  --box WxH         Bounding box in pixels, e.g. 1024x768 (default: $BOX)
  --dpi N           Output resolution in DPI (default: $DPI)
  --output-dir DIR  Directory for thumbnails (default: $OUT_DIR)
  -h, --help        Show this help
EOF
    exit 0
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --box)        BOX="$2";     shift 2 ;;
        --dpi)        DPI="$2";     shift 2 ;;
        --output-dir) OUT_DIR="$2"; shift 2 ;;
        -h|--help) usage ;;
        -*)       echo "Error: unknown option '$1'" >&2; exit 1 ;;
        *)        INPUT_DIR="$1"; shift ;;
    esac
done

# Validate --box format (WxH, case-insensitive x separator)
if ! [[ "$BOX" =~ ^([1-9][0-9]*)x([1-9][0-9]*)$ ]]; then
    echo "Error: --box must be WxH, e.g. 1024x768" >&2; exit 1
fi
BOX_W="${BASH_REMATCH[1]}"
BOX_H="${BASH_REMATCH[2]}"

# Precompute the long and short sides of the box once; the Script-Fu procedure
# receives these and orients them per-image based on each image's aspect ratio.
if (( BOX_W >= BOX_H )); then
    BOX_LONG=$BOX_W
    BOX_SHORT=$BOX_H
else
    BOX_LONG=$BOX_H
    BOX_SHORT=$BOX_W
fi

if ! [[ "$DPI" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: --dpi must be a positive integer" >&2; exit 1
fi

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
if [[ ! -x "$GIMP" ]]; then
    echo "Error: GIMP not found at $GIMP" >&2
    exit 1
fi

INPUT_DIR=$(realpath "$INPUT_DIR")
if [[ ! -d "$INPUT_DIR" ]]; then
    echo "Error: directory not found: $INPUT_DIR" >&2
    exit 1
fi

if [[ ! -d "$OUT_DIR" ]]; then
    mkdir "$OUT_DIR"
    echo "Created output directory: $OUT_DIR"
fi
OUT_DIR=$(realpath "$OUT_DIR")

# ---------------------------------------------------------------------------
# Collect image files (null-delimited to handle spaces/special chars)
# ---------------------------------------------------------------------------
IMAGE_FILES=()
while IFS= read -r -d '' f; do
    IMAGE_FILES+=("$f")
done < <(
    find "$INPUT_DIR" -maxdepth 1 -type f \( \
        -iname "*.jpg"  -o -iname "*.jpeg" -o \
        -iname "*.png"  -o -iname "*.tiff" -o \
        -iname "*.tif"  -o -iname "*.bmp"  -o \
        -iname "*.gif"  -o -iname "*.webp" -o \
        -iname "*.psd" \
    \) -print0 | sort -z
)

if [[ ${#IMAGE_FILES[@]} -eq 0 ]]; then
    echo "No supported image files found in: $INPUT_DIR"
    exit 0
fi

echo "Found ${#IMAGE_FILES[@]} image(s) — box=${BOX_LONG}×${BOX_SHORT}px (oriented per image), dpi=${DPI}"

# ---------------------------------------------------------------------------
# Build a temporary Script-Fu (Guile Scheme) script for GIMP
# ---------------------------------------------------------------------------
TMPSCRIPT=$(mktemp /tmp/gimp_thumbnails_XXXXXX.scm)
echo "Script-Fu file: $TMPSCRIPT  (kept on failure for inspection)"

# box-long / box-short are the long and short sides of the bounding box.
# The procedure aligns box-long with the image's long side and box-short with
# the image's short side, then scales uniformly so both dimensions fit.
cat > "$TMPSCRIPT" <<'SCHEME_EOF'
(define *progress-count* 0)

(define (generate-thumbnail input-path output-path box-long box-short dpi)
  (set! *progress-count* (+ *progress-count* 1))
  (display (string-append "Processing [" (number->string *progress-count*)
                          "/" (number->string *total-count*)
                          "] " input-path "\n"))
  (let* ((image  (car (gimp-file-load RUN-NONINTERACTIVE input-path input-path)))
         (width  (car (gimp-image-get-width  image)))
         (height (car (gimp-image-get-height image)))
         ; Orient the box to match the image: long↔long, short↔short
         (obw    (if (>= width height) box-long  box-short))
         (obh    (if (>= width height) box-short box-long))
         ; Uniform scale so both dimensions fit; never upscale
         (scale  (min 1.0
                      (/ (exact->inexact obw) width)
                      (/ (exact->inexact obh) height)))
         (new-w  (inexact->exact (round (* width  scale))))
         (new-h  (inexact->exact (round (* height scale)))))
    (gimp-context-set-interpolation INTERPOLATION-LINEAR)
    (gimp-image-scale image new-w new-h)
    (gimp-image-set-resolution image dpi dpi)
    (gimp-file-save RUN-NONINTERACTIVE image output-path)
    (gimp-image-delete image)
    (display (string-append "Generated  [" (number->string *progress-count*)
                            "/" (number->string *total-count*)
                            "] " output-path "\n"))))
SCHEME_EOF

# Inject total count; defined after the procedure but before any calls,
# so it is bound when generate-thumbnail first executes.
echo "(define *total-count* ${#IMAGE_FILES[@]})" >> "$TMPSCRIPT"

# Append one call per image file
for img in "${IMAGE_FILES[@]}"; do
    filename=$(basename "$img")
    base="${filename%.*}"
    output="${OUT_DIR}/${base}_thumbnail.png"

    # Escape backslashes then double-quotes for Scheme string literals
    esc_in="${img//\\/\\\\}";     esc_in="${esc_in//\"/\\\"}"
    esc_out="${output//\\/\\\\}"; esc_out="${esc_out//\"/\\\"}"

    echo "(generate-thumbnail \"$esc_in\" \"$esc_out\" $BOX_LONG $BOX_SHORT $DPI)" >> "$TMPSCRIPT"
    printf "  %-40s → %s\n" "$filename" "${base}_thumbnail.png"
done

echo "(gimp-quit 0)" >> "$TMPSCRIPT"

# ---------------------------------------------------------------------------
# Run GIMP once in headless batch mode
# ---------------------------------------------------------------------------
echo ""
echo "Running GIMP..."

"$GIMP" --no-interface --batch-interpreter plug-in-script-fu-eval -b "(load \"$TMPSCRIPT\")" 2>/dev/null

rm -f "$TMPSCRIPT"
echo ""
echo "Done. Thumbnails written to: $OUT_DIR"
