#!/bin/bash
set -euo pipefail

# Build-time app fetcher for FRAPPE_APPS (<git-url>[@<branch>], comma-separated).
# Repos already in apps/ (e.g. erpnext in the base image) reuse the pinned copy.
BENCH="/home/frappe/frappe-bench"
cd "$BENCH"

FRAPPE_APPS="${FRAPPE_APPS:-}"
: > frappe_apps.txt
needs_build=0

append_unique() {
  local app="$1"
  [ -n "$app" ] || return 0
  grep -qxF "$app" frappe_apps.txt || echo "$app" >> frappe_apps.txt
}

parse_app_spec() {
  local spec="$1"
  local path="${spec#*://}"
  path="${path#*/}"
  if [[ "$path" == *@* ]]; then
    APP_URL="${spec%@*}"
    APP_BRANCH="${spec##*@}"
  else
    APP_URL="$spec"
    APP_BRANCH="version-16"
  fi
  APP_URL="${APP_URL%/}"
}

list_app_dirs() {
  local dir
  for dir in apps/*/; do
    [ -d "$dir" ] || continue
    dir="${dir%/}"
    echo "${dir#apps/}"
  done | sort
}

IFS=',' read -ra app_specs <<< "$FRAPPE_APPS"
for raw in ${app_specs[@]+"${app_specs[@]}"}; do
  spec="${raw#"${raw%%[![:space:]]*}"}"
  spec="${spec%"${spec##*[![:space:]]}"}"
  [ -z "$spec" ] && continue

  parse_app_spec "$spec"
  repo="$(basename "${APP_URL%.git}")"

  if [ -d "apps/$repo" ]; then
    append_unique "$repo"
    continue
  fi

  before_file="$(mktemp)"
  list_app_dirs > "$before_file"
  bench get-app --skip-assets --branch "$APP_BRANCH" "$APP_URL"
  needs_build=1

  while IFS= read -r added; do
    append_unique "$added"
  done < <(comm -13 "$before_file" <(list_app_dirs))
  rm -f "$before_file"
done

# Base image already stores prebuilt assets at $BENCH/assets (sites/assets is removed).
# Only rebuild when new apps were cloned; strip .git dirs afterwards to shrink the image.
if [ "$needs_build" -eq 1 ]; then
  rm -rf "$BENCH/sites/assets"
  bench build
  rm -rf "$BENCH/assets"
  mv "$BENCH/sites/assets" "$BENCH/assets"
  find "$BENCH/apps" -mindepth 2 -maxdepth 2 -type d -name .git -exec rm -rf {} +
fi

grep -Fq '"website.bundle.css"' "$BENCH/assets/assets.json"
rm -rf "$BENCH/sites/assets"
ln -s "$BENCH/assets" "$BENCH/sites/assets"

# Snapshot ordered apps.txt (frappe first) outside sites/ so mounting a volume preserves it.
python3 - <<'PY'
import os
from pathlib import Path

apps = set(os.listdir("apps"))
src = Path("sites/apps.txt")
ordered = [a.strip() for a in src.read_text().splitlines() if a.strip() in apps] if src.exists() else []
if "frappe" in apps:
    ordered = ["frappe"] + [a for a in ordered if a != "frappe"]
for app in sorted(apps):
    if app not in ordered:
        ordered.append(app)
Path("apps.txt").write_text("\n".join(ordered) + "\n")
PY
