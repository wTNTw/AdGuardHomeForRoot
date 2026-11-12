#!/bin/bash
# Asserts that keep_custom_core really protects bin/AdGuardHome during an upgrade.
#
# The failure mode is silent: an upgrade re-extracts bin/* and a self-built or
# swapped-in core (the SNI fork, for instance) is replaced by the shipped one, so
# the feature it was installed for just disappears after the next module update.
#
# The function under test is lifted out of src/customize.sh, so this also fails if
# it is renamed or if the extraction stops honouring it.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ZIP="$WORK/module.zip"

pass=0
fail=0
check() {
  if eval "$2"; then pass=$((pass + 1)); echo "PASS  $1"; else fail=$((fail + 1)); echo "FAIL  $1"; fi
}

# A package that would overwrite the core and the filter cache, but never the yaml.
python3 - "$ZIP" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("scripts/tool.sh", "SHIPPED-SCRIPT")
    z.writestr("bin/AdGuardHome", "SHIPPED-CORE")
    z.writestr("bin/AdGuardHome.yaml", "shipped: yaml\n")
    z.writestr("bin/data/filters/1.txt", "shipped-filter")
PY

# Lift the real implementation out of the installer.
FN="$WORK/fn.sh"
sed -n '/^keep_custom_core()/,/^}/p;/^extract_keep_config()/,/^}/p' src/customize.sh > "$FN"
if ! grep -q '^extract_keep_config()' "$FN" || ! grep -q '^keep_custom_core()' "$FN"; then
  echo "FAIL  could not extract keep_custom_core / extract_keep_config from customize.sh"
  exit 1
fi

setup() {  # $1 = keep_custom_core value
  rm -rf "$WORK/agh"
  mkdir -p "$WORK/agh/bin/data/filters" "$WORK/agh/scripts"
  echo "CUSTOM-CORE" > "$WORK/agh/bin/AdGuardHome"
  echo "user: yaml" > "$WORK/agh/bin/AdGuardHome.yaml"
  echo "user-filter" > "$WORK/agh/bin/data/filters/1.txt"
  echo "OLD-SCRIPT" > "$WORK/agh/scripts/tool.sh"
  printf 'enable_iptables=true\nkeep_custom_core=%s\n' "$1" > "$WORK/agh/settings.conf"
}

run_extract() {
  (
    set +e
    AGH_DIR="$WORK/agh"
    ZIPFILE="$ZIP"
    info() { :; }
    error() { echo "error: $2"; exit 9; }
    . "$FN"
    extract_keep_config
  )
}

echo "== keep_custom_core=true"
setup true
run_extract
check "the custom core is preserved" "[ \"\$(cat '$WORK/agh/bin/AdGuardHome')\" = CUSTOM-CORE ]"
check "the user's yaml is preserved" "[ \"\$(cat '$WORK/agh/bin/AdGuardHome.yaml')\" = 'user: yaml' ]"
check "other files under bin/ are still updated" "[ \"\$(cat '$WORK/agh/bin/data/filters/1.txt')\" = shipped-filter ]"
check "scripts are always updated" "[ \"\$(cat '$WORK/agh/scripts/tool.sh')\" = SHIPPED-SCRIPT ]"

echo
echo "== keep_custom_core=false (the default)"
setup false
run_extract
check "the shipped core is installed" "[ \"\$(cat '$WORK/agh/bin/AdGuardHome')\" = SHIPPED-CORE ]"
check "the user's yaml is still preserved" "[ \"\$(cat '$WORK/agh/bin/AdGuardHome.yaml')\" = 'user: yaml' ]"

echo
echo "== keep_custom_core=true but the settings file is missing"
rm -rf "$WORK/agh"
mkdir -p "$WORK/agh/bin"
echo "CUSTOM-CORE" > "$WORK/agh/bin/AdGuardHome"
run_extract
check "without a settings.conf nothing is protected" "[ \"\$(cat '$WORK/agh/bin/AdGuardHome')\" = SHIPPED-CORE ]"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
