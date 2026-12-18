#!/bin/sh
# Bundle the upstream Skydive kernel for JavaScriptCore.
#
# This is the same adaptation Android applies in SkydiveCalls.kt, and only that:
#   1. drop `import` lines (node builtins and timing.json come from the host),
#   2. strip a leading `export ` (no module system inside the JSContext),
#   3. concatenate commands -> android -> session -> peer,
#   4. prepend the real timing.json as `const timing`.
# No line inside the kernel is rewritten. Re-running the build picks up upstream
# edits to kernel/runtime/skydive/*.mjs with no Swift change.
set -eu

KERNEL="${SRCROOT}/../kernel/runtime/skydive"
OUT_DIR="${BUILT_PRODUCTS_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
OUT="${OUT_DIR}/skydive.mjs"

for source in commands android session peer; do
    test -f "${KERNEL}/${source}.mjs" || { echo "error: missing ${KERNEL}/${source}.mjs" >&2; exit 1; }
done
test -f "${KERNEL}/timing.json" || { echo "error: missing ${KERNEL}/timing.json" >&2; exit 1; }

mkdir -p "${OUT_DIR}"
TMP="${OUT}.tmp"

{
    printf 'const timing = '
    tr -d '\n' < "${KERNEL}/timing.json"
    printf ';\n'
    for source in commands android session peer; do
        printf '// ---- %s.mjs ----\n' "${source}"
        grep -v '^import ' "${KERNEL}/${source}.mjs" | sed 's/^export //'
        printf '\n'
    done
} > "${TMP}"

mv "${TMP}" "${OUT}"
echo "bundled kernel -> ${OUT}"
