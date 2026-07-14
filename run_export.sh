#!/usr/bin/env bash
# Automates the tap-dynamics-bc -> CSV export pipeline:
#   venv setup -> install -> discover -> field selection -> sync -> CSV
#
# Usage:
#   ./run_export.sh            # normal run, asks before re-selecting fields
#   SKIP_SELECT=1 ./run_export.sh   # never re-run interactive field selection
#   RESELECT=1 ./run_export.sh      # always re-run interactive field selection
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SECRETS_DIR="$SCRIPT_DIR/.secrets"
OUTPUT_DIR="$SCRIPT_DIR/output"
CONFIG="$SECRETS_DIR/config.json"
CATALOG="$SECRETS_DIR/catalog.json"
CATALOG_SELECTED="$SECRETS_DIR/catalog-selected.json"
DATA_FILE="$SECRETS_DIR/data.singer"
TARGET_CSV_CONFIG="$SECRETS_DIR/target-csv-config.json"

if [ ! -f "$CONFIG" ]; then
  echo "Missing $CONFIG — set up your config.json first." >&2
  exit 1
fi

# --- locate or create venv (reuses an existing one only if its Python satisfies
#     the project's "<3.11,>=3.7.1" constraint from pyproject.toml; poetry-core==1.0.8
#     can't build under 3.11+, so a mismatched venv fails cryptically at install time) ---
venv_is_compatible() {
  local py="$1/bin/python"
  [ -x "$py" ] && "$py" -c 'import sys; sys.exit(0 if sys.version_info < (3, 11) else 1)'
}

VENV_DIR=""
TARGET_VENV="$SCRIPT_DIR/.venv"
for candidate in "$SCRIPT_DIR/.venv" "$SCRIPT_DIR/../.venv"; do
  if [ -d "$candidate" ]; then
    TARGET_VENV="$candidate"
    if venv_is_compatible "$candidate"; then
      VENV_DIR="$candidate"
    else
      echo "==> Found venv at $candidate but its Python is >=3.11 (project needs <3.11) — recreating it" >&2
      rm -rf "$candidate"
    fi
    break
  fi
done

if [ -z "$VENV_DIR" ]; then
  echo "==> No compatible venv found, creating one at $TARGET_VENV (Python 3.10)"
  PY310="$(command -v python3.10 || true)"
  if [ -z "$PY310" ]; then
    echo "python3.10 not found. Install it first: brew install python@3.10" >&2
    exit 1
  fi
  "$PY310" -m venv "$TARGET_VENV"
  VENV_DIR="$TARGET_VENV"
fi

echo "==> Using venv: $VENV_DIR"
# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"

echo "==> Installing tap-dynamics-bc (editable)"
pip install -q -e .

# target-csv (and other older Singer targets) still import pkg_resources directly,
# which recent setuptools no longer ships.
echo "==> Pinning setuptools<81 (target-csv needs legacy pkg_resources)"
pip install -q "setuptools<81"

echo "==> Ensuring singer-discover is installed"
pip show singer-discover >/dev/null 2>&1 || \
  pip install -q "https://github.com/hotgluexyz/singer-discover/archive/master.zip"

echo "==> Ensuring target-csv is installed"
pip install -q "git+https://github.com/hotgluexyz/target-csv.git"

mkdir -p "$OUTPUT_DIR"

echo "==> Discovering catalog"
tap-dynamics-bc --config "$CONFIG" --discover > "$CATALOG"

if [ -f "$CATALOG_SELECTED" ] && [ "${RESELECT:-}" != "1" ] && [ "${SKIP_SELECT:-}" != "1" ]; then
  read -r -p "catalog-selected.json already exists — re-run interactive field selection? [y/N] " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    singer-discover --input "$CATALOG" --output "$CATALOG_SELECTED"
  fi
elif [ "${SKIP_SELECT:-}" = "1" ]; then
  if [ ! -f "$CATALOG_SELECTED" ]; then
    echo "SKIP_SELECT=1 but $CATALOG_SELECTED does not exist yet." >&2
    exit 1
  fi
  echo "==> Skipping field selection (using existing catalog-selected.json)"
else
  singer-discover --input "$CATALOG" --output "$CATALOG_SELECTED"
fi

echo "==> Syncing data"
tap-dynamics-bc --config "$CONFIG" --catalog "$CATALOG_SELECTED" > "$DATA_FILE"

echo "==> Writing CSVs to $OUTPUT_DIR"
printf '{"destination_path": "%s"}' "$OUTPUT_DIR" > "$TARGET_CSV_CONFIG"
target-csv --config "$TARGET_CSV_CONFIG" < "$DATA_FILE"

echo "==> Done. CSVs are in $OUTPUT_DIR"
