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
    starts = list(re.finditer(r"\b" + re.escape(type_name) + r"\s*\{", source))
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
        if re.search(r"\b" + re.escape(field.split(":")[0]) + r"\s*:", body):
            continue
        source = source[:closing] + "    " + field + "\n" + source[closing:]
    p.write_text(source, encoding="utf-8")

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

p = Path("extras/mods/botanypots/src/pot.rs")
s = p.read_text(encoding="utf-8")
s = s.replace("Registrar, Screen,", "Registrar, Screen, ScreenSlot,")
s = re.sub(r"Some\(\[([0-9.]+),\s*([0-9.]+)\]\)", r"Some(ScreenSlot { position: [\1, \2], no_item_icon: None })", s)
s = s.replace("slots.push(Some([x, y]));", "slots.push(Some(ScreenSlot { position: [x, y], no_item_icon: None }));")
p.write_text(s, encoding="utf-8")

# This source snapshot references a fluid texture that is absent from its own assets.
# Use the mod's existing fluid-addon texture so the package validator can include the model.
model = Path("extras/mods/oritech/assets/oritech/models/block/machine_combi_addon.json")
if model.exists():
    s = model.read_text(encoding="utf-8")
    s = s.replace("oritech:block/fluid/fluid_strange_pale_2", "oritech:block/machine_fluid_addon_off")
    model.write_text(s, encoding="utf-8")

# Horizon's capability registration is now a two-stage read-only provider. Bridge the
# older ServerHost/BlockSide closures through CapabilityOffer::offer for acquisition.
def bridge_capability_callbacks(path, fallback):
    source = Path(path).read_text(encoding="utf-8")
    pattern = re.compile(r"(?P<move>move\s+)?\|host, at(?P<args>, state, entity|: BlockSide, _, _)\|\s*\{")
    while True:
        match = pattern.search(source)
        if not match:
            break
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
            raise SystemExit(f"{path}: unmatched capability callback")
        body = source[opening + 1:closing]
        move_inner = "move " if match.group("move") else ""
        args = match.group("args")
        if args == ", state, entity":
            outer = "|_level, _pos, _side, state, entity, offer|"
        else:
            outer = "|_level, _pos, _side, _state, _entity, offer|"
        # A legacy `move` provider may capture loop-local tier/config values.
        # Preserve that ownership on the new outer callback as well.
        if match.group("move"):
            outer = "move " + outer
        # Old providers return Option<Box<Handler>>. The new API requires a concrete
        # handler after an offer, so preserve their early-None logic and use an inert
        # handler only for the old no-answer case.
        bridged = outer + " {\n                offer.offer(" + move_inner + "|host, at| {\n                    (|| {" + body + "\n                    })().unwrap_or_else(|| " + fallback + ")\n                });\n            }"
        source = source[:match.start()] + bridged + source[closing + 1:]
    Path(path).write_text(source, encoding="utf-8")

empty_items = """
struct EmptyItems;
impl mod_api::ResourceHandler<mod_api::ItemResource> for EmptyItems {
    fn size(&self, _: &mut dyn mod_api::ServerHost) -> usize { 0 }
    fn resource(&self, _: &mut dyn mod_api::ServerHost, _: usize) -> Option<mod_api::ItemResource> { None }
    fn amount(&self, _: &mut dyn mod_api::ServerHost, _: usize) -> u32 { 0 }
    fn capacity(&self, _: &mut dyn mod_api::ServerHost, _: usize, _: &mod_api::ItemResource) -> u32 { 0 }
    fn insert(&self, _: &mut dyn mod_api::ServerHost, _: &mod_api::Transaction, _: usize, _: &mod_api::ItemResource, _: u32) -> u32 { 0 }
    fn extract(&self, _: &mut dyn mod_api::ServerHost, _: &mod_api::Transaction, _: usize, _: &mod_api::ItemResource, _: u32) -> u32 { 0 }
}
"""

# The generic barrel item model points at a missing abstract model. Repoint it
# to the existing acacia barrel block model so every referenced parent is packaged.
barrel_item = Path("extras/mods/sophisticatedcore/assets/sophisticatedstorage/models/item/barrel.json")
if barrel_item.exists():
    import json
    model_data = json.loads(barrel_item.read_text(encoding="utf-8"))
    if model_data.get("parent") == "sophisticatedstorage:block/barrel":
        model_data["parent"] = "sophisticatedstorage:block/barrel/acacia"
        barrel_item.write_text(json.dumps(model_data, separators=(",", ":")) + "\\n", encoding="utf-8")

for mod in ("toms_storage", "sophisticatedcore"):
    path = Path("extras/mods") / mod / "src/lib.rs"
    source = path.read_text(encoding="utf-8")
    if "struct EmptyItems;" not in source:
        marker = "const NS" if mod == "toms_storage" else "use contents::Contents;"
        if marker not in source:
            raise SystemExit(f"{mod}: could not find insertion point for empty handler")
        source = source.replace(marker, empty_items + "\n" + marker, 1)
        path.write_text(source, encoding="utf-8")

bridge_capability_callbacks(Path("extras/mods/powah/src/lib.rs"),
    "Box::new(mod_api::EmptyEnergyHandler) as Box<dyn mod_api::EnergyHandler>")
for mod in ("toms_storage", "sophisticatedcore"):
    bridge_capability_callbacks(Path("extras/mods") / mod / "src/lib.rs",
        "Box::new(EmptyItems) as Box<dyn mod_api::ResourceHandler<mod_api::ItemResource>>")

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
    lines = manifest.splitlines()
    try:
        native_index = lines.index("[native]")
    except ValueError:
        raise SystemExit(f"{mod_id}: could not find the trailing [native] pin")
    manifest_path.write_text("\n".join(lines[:native_index]).rstrip() + "\n", encoding="utf-8")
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
