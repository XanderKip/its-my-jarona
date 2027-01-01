#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

WORK="$ROOT/.mod-build-src"
OUT="$ROOT/mod-artifacts"
BIN="$ROOT/target/release/cargo-horizon-mod"

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT" extras/mods

fetch_repo() {
  local slug="$1"
  local sha="$2"
  local dir="$WORK/${slug//\//_}"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "https://github.com/$slug.git"
  git -C "$dir" fetch --quiet --depth 1 origin "$sha"
  git -C "$dir" checkout --quiet --detach FETCH_HEAD
  printf '%s\n' "$dir"
}

archive_project() {
  local repo_dir="$1" source_path="$2" destination="$3"
  mkdir -p "$destination"
  if [ "$source_path" = "." ]; then
    git -C "$repo_dir" archive HEAD | tar -x -C "$destination"
  else
    local depth
    depth="$(awk -F/ '{print NF}' <<< "$source_path")"
    git -C "$repo_dir" archive HEAD "$source_path" | tar -x -C "$destination" --strip-components="$depth"
  fi
}

# Pin every source snapshot so a later upstream update cannot silently change this build.
BOTANY="$(fetch_repo AdLf0208/botany_pots 2921eb55eb91cabbf291d980387e1ebe4490b82b)"
ORITECH="$(fetch_repo AdLf0208/oritech 0f5826b29a48d08a880f3cf0683670d732430c49)"
POWAH="$(fetch_repo AdLf0208/powah_rearchitected 2b807588ae24be42325037f197b7130aa59c3138)"
LAVOIDE="$(fetch_repo lavoide/horizon-ports e0cb8b7e8cd5924fd57d4e103431ceaf2c6d7319)"
DURABILITY="$(fetch_repo Jorungandr/horizon-rust-mods cbb735a7c8dcf9cc2e40533c7d6fd5e23cf90a3c)"
DYNAMIC_LIGHT="$(fetch_repo gutirodrii/horizon-mods-src bd6ce174b0d79415a3f659430f02c3f50faf477c)"

archive_project "$BOTANY" "." extras/mods/botanypots
archive_project "$ORITECH" "." extras/mods/oritech
archive_project "$POWAH" "." extras/mods/powah
archive_project "$LAVOIDE" "carryon" extras/mods/carryon
archive_project "$LAVOIDE" "toms_storage" extras/mods/toms_storage
archive_project "$LAVOIDE" "sophisticatedcore" extras/mods/sophisticatedcore
archive_project "$DURABILITY" "native/durability" extras/mods/durability
archive_project "$DYNAMIC_LIGHT" "dynamic_light" extras/mods/dynamic_light

# Bridge the 26.3-era source snapshots to this checkout's current 26.3 API.
# These are structural API additions; the defaults preserve the mods' old behaviour.
python3 <<'PY'
from pathlib import Path
import re

def add_field(path, type_name, field):
    p = Path(path)
    source = p.read_text(encoding="utf-8")
    starts = list(re.finditer(r"\\b" + re.escape(type_name) + r"\\s*\\{", source))
    for match in reversed(starts):
        opening = source.find("{", match.start())
        depth = 0
        closing = None
        for i in range(opening, len(source)):
            if source[i] == "{":
                depth += 1
            elif source[i] == "}":
                depth -= 1
                if depth == 0:
                    closing = i
                    break
        if closing is None:
            raise SystemExit(f"{path}: unmatched {type_name} literal")
        body = source[opening:closing]
        if re.search(r"\\b" + re.escape(field.split(":")[0]) + r"\\s*:", body):
            continue
        source = source[:closing] + "    " + field + "\\n" + source[closing:]
    p.write_text(source, encoding="utf-8")

# New facing properties are optional; None keeps faces fixed in world space.
for mod, files in {
    "botanypots": ["src/pot.rs"],
    "oritech": ["src/support.rs"],
    "powah": ["src/powah.rs"],
}.items():
    for file in files:
        path = Path("extras/mods") / mod / file
        add_field(path, "ModContainer", "facing: None,")
        if mod in ("oritech", "powah"):
            add_field(path, "ModEnergyBuffer", "facing: None,")

# Screen slots now carry a position plus an optional empty-slot icon.
p = Path("extras/mods/botanypots/src/pot.rs")
s = p.read_text(encoding="utf-8")
s = s.replace("Registrar, Screen,\n", "Registrar, Screen, ScreenSlot,\n")
s = re.sub(r"Some\\(\\[([0-9.]+),\\s*([0-9.]+)\\]\\)", r"Some(ScreenSlot { position: [\\1, \\2], no_item_icon: None })", s)
p.write_text(s, encoding="utf-8")

# Block capability providers gained two trailing context arguments.
for mod, files in {
    "powah": ["src/lib.rs"],
    "toms_storage": ["src/lib.rs"],
    "sophisticatedcore": ["src/lib.rs"],
}.items():
    for file in files:
        p = Path("extras/mods") / mod / file
        s = p.read_text(encoding="utf-8")
        s = s.replace("|host, at, state, entity|", "|host, at, state, entity, _, _|")
        s = s.replace("|host, at: BlockSide, _, _|", "|host, at: BlockSide, _, _, _, _|")
        p.write_text(s, encoding="utf-8")
PY

# Build the CLI and the matching shared WASM standard library from this exact game checkout.
cargo +1.99.1 build --release --locked -p cargo-horizon-mod
"$BIN" wasm-std "$OUT/horizon-wasm-std.wasm"

# These eight projects use only the mod API (no native.mixin/native.loop/game patch).
# Repoint the API dependency at this checkout so the compiler sees the handheld port's exact API.
python3 <<'PY'
from pathlib import Path
import re
import tomllib

ids = [
    "botanypots", "oritech", "powah", "carryon",
    "toms_storage", "sophisticatedcore", "durability", "dynamic_light",
]
old_path = '".horizon/sdk/api/crates/horizon-mod-api"'
new_path = '"../../../crates/horizon-mod-api"'

for mod_id in ids:
    root = Path("extras/mods") / mod_id
    cargo_path = root / "Cargo.toml"
    manifest_path = root / "horizon-mod.toml"
    cargo = cargo_path.read_text(encoding="utf-8")
    manifest = manifest_path.read_text(encoding="utf-8")

    if old_path not in cargo:
        raise SystemExit(f"{mod_id}: expected SDK path dependency not found")
    cargo = cargo.replace(old_path, new_path)
    cargo_data = tomllib.loads(cargo)
    if "workspace" not in cargo_data:
        cargo = cargo.rstrip() + "\n\n[workspace]\n"
    cargo_path.write_text(cargo, encoding="utf-8")

    data = tomllib.loads(manifest)
    native = data.get("native")
    if not isinstance(native, dict):
        raise SystemExit(f"{mod_id}: expected a native manifest")
    forbidden = set(native) - {"game", "horizon", "mixins"}
    if forbidden:
        raise SystemExit(f"{mod_id}: native-only features cannot be converted to WASM: {sorted(forbidden)}")
    updated, count = re.subn(r"(?ms)^\[native\]\s*\n.*\Z", "", manifest, count=1)
    if count != 1:
        raise SystemExit(f"{mod_id}: could not remove the trailing [native] pin")
    manifest_path.write_text(updated.rstrip() + "\n", encoding="utf-8")
PY

failures=0
: > "$OUT/build-summary.txt"
printf '%s\n' "Built against the Horizon source tree in this R36H fork." >> "$OUT/build-summary.txt"
printf '%s\n' "Performance Boost is intentionally excluded: it declares a native.mixin and cannot be a WASM mod." >> "$OUT/build-summary.txt"

for id in botanypots oritech powah carryon toms_storage sophisticatedcore durability dynamic_light; do
  project="$ROOT/extras/mods/$id"
  log="$OUT/$id-build.log"
  echo "=== Building $id ==="
  if (cd "$project" && "$BIN" build --wasm) >"$log" 2>&1; then
    package="$(find "$project/target/horizon-mod" -maxdepth 1 -type f -name '*.hmod' -print -quit 2>/dev/null || true)"
    if [ -n "$package" ]; then
      cp "$package" "$OUT/"
      printf 'PASS %s (%s)\n' "$id" "$(basename "$package")" | tee -a "$OUT/build-summary.txt"
    else
      printf 'FAIL %s: build succeeded but no .hmod was found\n' "$id" | tee -a "$OUT/build-summary.txt"
      failures=$((failures + 1))
    fi
  else
    printf 'FAIL %s: see %s-build.log\n' "$id" "$id" | tee -a "$OUT/build-summary.txt"
    tail -n 35 "$log" || true
    failures=$((failures + 1))
  fi
done

{
  echo
  echo "Add these one at a time to ports/horizon/game/horizon-mods.txt:"
  for id in botanypots oritech powah carryon toms_storage sophisticatedcore durability dynamic_light; do
    if find "$OUT" -maxdepth 1 -type f -name "$id*.hmod" -print -quit | grep -q .; then
      echo "mod.$id:true"
    fi
  done
} > "$OUT/horizon-mods-additions.txt"

cat "$OUT/build-summary.txt"
if [ "$failures" -ne 0 ]; then
  exit 1
fi
