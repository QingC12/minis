#!/bin/sh
# Codex CLI 0.180.0 freeform `apply_patch` executor for the Minis Alpine rootfs.
# Translates the official `*** Begin Patch` grammar into a unified diff and
# applies it with busybox `patch -p0` (Add File / Update File); Delete File is
# executed directly with `rm -f`.
# Installed at /usr/local/bin/apply_patch by deps/prepare_alpine_rootfs.sh.
set -e

TMP_DIFF=$(mktemp /tmp/.codex_patch_diff.XXXXXX)
TMP_DEL=$(mktemp /tmp/.codex_patch_del.XXXXXX)
trap 'rm -f "$TMP_DIFF" "$TMP_DEL"' EXIT HUP INT TERM

awk -v del_file="$TMP_DEL" '
function shq(s) {
    gsub(/'"'"'/, "'"'"'\\'"'"''"'"'", s)
    return "'"'"'" s "'"'"'"
}
function flush() {
    if (mode == "" || mode == "delete") { mode = ""; body = ""; old_count = 0; new_count = 0; return }
    if (mode == "add") {
        diff_path = path
        sub(/^\//, "", diff_path)
        print "--- /dev/null"
        print "+++ " diff_path
        printf "@@ -0,0 +1,%d @@\n", new_count
    } else if (mode == "update") {
        diff_path = path
        sub(/^\//, "", diff_path)
        print "--- " diff_path
        print "+++ " diff_path
        printf "@@ -1,%d +1,%d @@\n", old_count, new_count
    }
    if (body != "") print body
    body = ""
    old_count = 0
    new_count = 0
    mode = ""
}
{
    line = $0
    sub(/\r$/, "", line)
    if (line ~ /^\*\*\* Begin Patch/) { next }
    if (line ~ /^\*\*\* End Patch/) { flush(); next }
    if (line ~ /^\*\*\* Add File:/) {
        flush()
        mode = "add"
        path = line
        sub(/^\*\*\* Add File:[ \t]*/, "", path)
        next
    }
    if (line ~ /^\*\*\* Delete File:/) {
        flush()
        path = line
        sub(/^\*\*\* Delete File:[ \t]*/, "", path)
        printf "rm -f %s\n", shq(path) >> del_file
        mode = "delete"
        next
    }
    if (line ~ /^\*\*\* Update File:/) {
        flush()
        mode = "update"
        path = line
        sub(/^\*\*\* Update File:[ \t]*/, "", path)
        next
    }
    if (line ~ /^\*\*\* Move to:/ || line ~ /^@@/) { next }
    if (mode != "add" && mode != "update") { next }
    if (substr(line, 1, 1) == "+") {
        new_count++
        body = (body == "" ? line : body "\n" line)
    } else if (substr(line, 1, 1) == "-") {
        old_count++
        body = (body == "" ? line : body "\n" line)
    } else if (substr(line, 1, 1) == " ") {
        old_count++
        new_count++
        body = (body == "" ? line : body "\n" line)
    } else if (line == "") {
        old_count++
        new_count++
        body = (body == "" ? " " : body "\n ")
    }
}
END { flush() }
' > "$TMP_DIFF"

if [ -s "$TMP_DEL" ]; then
    sh "$TMP_DEL"
fi

if ! grep -q '^--- ' "$TMP_DIFF"; then
    exit 0
fi

# Paths in the generated diff are root-relative (leading "/" stripped), so
# apply from "/" with -p0; GNU/busybox patch reject absolute filenames.
cd /
if command -v patch >/dev/null 2>&1; then
    patch -p0 -i "$TMP_DIFF"
elif command -v busybox >/dev/null 2>&1; then
    busybox patch -p0 -i "$TMP_DIFF"
else
    printf 'apply_patch: no patch implementation available\n' >&2
    exit 127
fi
