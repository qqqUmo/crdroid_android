#!/bin/bash
# Build; when an attempt fails, keep the synced tree and wait for a fix pushed to
# this repo or to any project in local_manifests.xml, re-sync only what changed,
# then build again. Stops at the job time budget.
# Run from the top of the source tree. Needs JOB_START, JOB_BUDGET_MIN, DEVICE,
# VARIANT, TARGET, WAIT_FOR_FIX, MANIFESTS_DIR.
set -u

# Stop building early enough to save out/ for the next run (ci/state.sh).
SAVE_MIN=${SAVE_MIN:-45}
deadline=$(( JOB_START + (JOB_BUDGET_MIN - SAVE_MIN) * 60 ))
minutes_left() { echo $(( (deadline - $(date +%s)) / 60 )); }
manifest_head() { git ls-remote "https://github.com/$GITHUB_REPOSITORY" "refs/heads/$GITHUB_REF_NAME" | cut -f1; }

# "<path> <url> <sha>" for every project in local_manifests.xml
project_heads() {
    python3 - "$MANIFESTS_DIR/local_manifests.xml" <<'PY' |
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
remotes = {r.get("name"): r.get("fetch").rstrip("/") for r in root.iter("remote")}
for p in root.iter("project"):
    print(p.get("path"), f'{remotes[p.get("remote")]}/{p.get("name")}', p.get("revision"))
PY
    while read -r path url rev; do
        echo "$path $url $(git ls-remote "$url" "refs/heads/$rev" | cut -f1)"
    done
}

# "<path> <hash of the project's manifest entry>": catches linkfile/copyfile
# edits that leave the revision alone
project_entries() {
    python3 - "$MANIFESTS_DIR/local_manifests.xml" <<'PY'
import hashlib, sys, xml.etree.ElementTree as ET
for p in ET.parse(sys.argv[1]).getroot().iter("project"):
    print(p.get("path"), hashlib.sha1(ET.tostring(p)).hexdigest())
PY
}

# Publish the failure to the ci-status branch so it can be read while the job waits.
publish_status() {
    local dir=/tmp/ci-status
    rm -rf "$dir" && mkdir -p "$dir" && cd "$dir" || return
    git init -q && git checkout -q -b ci-status
    {
        echo "run: $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
        echo "attempt: $1  rc: $2  state: $3  time: $(date -u +%FT%TZ)  minutes_left: $(minutes_left)"
        df -h /build | tail -1
        mountpoint -q /build/src && df -h /build/src | tail -1
        mountpoint -q /build/src/out && { df -h /build/src/out | tail -1; sudo compsize -x /build/src/out 2>/dev/null | tail -3; }
        echo "---- preparation ----"
        tail -25 /build/prep.log 2>/dev/null
        echo "---- errors ----"
        grep -nE -A6 'error:|FAILED:|ERROR:|Error:|fatal:' /build/build.log | grep -v '^\[ *[0-9]*% ' | head -300
        echo "---- tail ----"
        tail -80 /build/build.log
    } > status.txt
    git add status.txt && git -c user.name=ci -c user.email=ci@localhost commit -qm "attempt $1: $3"
    git push -qf "https://x-access-token:$GH_TOKEN@github.com/$GITHUB_REPOSITORY" ci-status
    cd - > /dev/null
}

wait_for_fix() {
    local old_manifest=$1 now_manifest
    echo "::warning::Build failed. Waiting for a fix to be pushed ($(minutes_left)m left; cancel the run to stop)."
    while [ "$(minutes_left)" -gt 20 ]; do
        sleep 60
        now_manifest=$(manifest_head)
        if [ -n "$now_manifest" ] && [ "$now_manifest" != "$old_manifest" ]; then
            git -C "$MANIFESTS_DIR" fetch -q origin "$GITHUB_REF_NAME" && git -C "$MANIFESTS_DIR" reset -q --hard FETCH_HEAD
            return 0
        fi
        project_heads > /tmp/heads.new
        cmp -s /tmp/heads.old /tmp/heads.new || return 0
    done
    return 1
}

resync_changed() {
    cp "$MANIFESTS_DIR/local_manifests.xml" "$MANIFESTS_DIR/ci/remove_unneeded.xml" .repo/local_manifests/
    project_heads > /tmp/heads.new
    local changed
    project_entries > /tmp/entries.new
    changed=$( { diff /tmp/heads.old /tmp/heads.new; diff /tmp/entries.old /tmp/entries.new; } |
        sed -n 's/^> \([^ ]*\) .*/\1/p' | sort -u)
    echo "Re-syncing: ${changed:-nothing}"
    # repo itself breaks with the build-manifest shim in place
    [ -e .repo/repo/repo.real ] && mv -f .repo/repo/repo.real .repo/repo/repo
    for path in $changed; do
        rm -rf "$path" ".repo/projects/$path.git"
        repo sync -c --force-sync --no-clone-bundle --no-tags "$path" < /dev/null || return 1
    done
    mv /tmp/heads.new /tmp/heads.old
    mv /tmp/entries.new /tmp/entries.old
}

# Delete toolchain versions the build does not use (several GB each), plus a few
# large test-only trees. Missing test deps are tolerated via ALLOW_MISSING_DEPENDENCIES.
# Soong's analysis needs far more than the 16 GB of RAM; without the disk swap
# file the runner gets killed. Put it back if it was dropped and there is room.
ensure_disk_swap() {
    local avail
    avail=$(df -BM --output=avail / | tail -1 | tr -dc 0-9)
    if ! swapon --show=NAME --noheadings | grep -qx /swapfile && [ "${avail:-0}" -ge 8192 ]; then
        echo "Re-creating the disk swap file for the analysis"
        sudo fallocate -l 5G /swapfile && sudo chmod 600 /swapfile && sudo mkswap -q /swapfile && sudo swapon -p 10 /swapfile
        avail=$(df -BM --output=avail / | tail -1 | tr -dc 0-9)
    fi
    # The analysis peaks well above RAM + zram (Android 17 + crDroid: past
    # 16 GB RAM + 37 GB swap); add as much as the disk allows, keeping 8 GB free.
    # The build outputs are restored only after the analysis, so most of the
    # disk is free here and the extra swap gives soong_build's large live heap
    # room to finish instead of GC-thrashing once it reaches GOMEMLIMIT.
    local size=$(( ${avail:-0} - 8192 ))
    [ "$size" -gt 49152 ] && size=49152
    if ! swapon --show=NAME --noheadings | grep -qx /swapfile2 && [ "$size" -ge 2048 ]; then
        echo "Adding a ${size}M second swap file for the analysis (${avail}M free)"
        sudo fallocate -l "${size}M" /swapfile2 && sudo chmod 600 /swapfile2 && sudo mkswap -q /swapfile2 && sudo swapon -p 10 /swapfile2
    fi
    swapon --show
}

# out/ grows every run, leaving less disk for swap, and once RAM + swap run out
# the runner dies without saving out/. A Go memory limit makes soong_build
# collect garbage harder near that point instead. soong_ui starts the
# bootstrap ninja with only TOP and PATH set, so pass it through a wrapper.
limit_soong_memory() {
    local nb=prebuilts/build-tools/linux-x86/bin/ninja mem swap lim
    [ -e "$nb.real" ] || mv "$nb" "$nb.real" || return
    mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    swap=$(awk '/^SwapTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    # Leave room for the compressed zram pages and everything else. The large
    # headroom above the live heap matters: with the limit just above it, GC
    # cycles run back-to-back over a swapped heap for hours (run 52731308490).
    lim=$(( mem + swap - 12288 ))
    printf '#!/bin/sh\nGOMEMLIMIT=%sMiB exec %s "$@"\n' "$lim" "$PWD/$nb.real" > "$nb"
    chmod 755 "$nb"
    echo "soong_build memory limit: ${lim}M (RAM ${mem}M + swap ${swap}M)"
}

prune_tree() {
    local default keep d v base clang=prebuilts/clang/host/linux-x86
    # Default clang: ClangDefaultVersion up to Android 16, the
    # RELEASE_BUILD_CLANG_VERSION release flag from Android 17 on.
    default=$( { sed -n 's/.*ClangDefaultVersion *= *"\(clang-[^"]*\)".*/\1/p' build/soong/cc/config/global.go
                 grep -rl --include=RELEASE_BUILD_CLANG_VERSION.textproto . build/release vendor/*/release 2>/dev/null |
                     xargs -r grep -hoE '"clang-r[0-9]+[a-z]?"' | tr -d '"'; } | sort -u)
    # Without the default, pruning would delete the compiler the build uses.
    [ -n "$default" ] || { echo "::warning::Default clang version not found, not pruning $clang"; }
    # Plus any other version the build system pins (e.g. bindgen's).
    keep=$( { echo "$default"
              [ -n "$default" ] && grep -rhoE '"clang-r[0-9]+[a-z]?"' build/soong/rust/config build/soong/rust/bindgen.go | tr -d '"'; } |
            sed '/^$/d' | sort -u)
    # The tree is freshly synced and nothing prunes before this point, so a
    # missing version is simply not in this clang revision: release configs
    # that are not selected name clangs too. (Re-syncing cost 12 min a run.)
    for v in $keep; do
        [ -d "$clang/$v" ] || echo "$clang/$v is not in the synced tree, assuming it is unused"
    done
    if [ -n "$keep" ]; then
        for d in "$clang"/clang-r*; do
            [ -L "$d" ] && continue
            grep -qx "$(basename "$d")" <<< "$keep" && continue
            # Keep anything a symlink (clang-stable, llvm-binutils-stable, ...) points into.
            find "$clang" -maxdepth 1 -type l -exec readlink {} \; | grep -q "$(basename "$d")" && continue
            echo "Pruning $d (keeping:" $keep")"; rm -rf "$d"
        done
    fi
    # Rust: prebuilts/rust/ up to Android 16, RustDefaultBase (prebuilts/rust-toolchain/,
    # ~13 GB with three versions per host) from Android 17 on.
    v=$(sed -n 's/.*RustDefaultVersion *= *"\([0-9.]*\)".*/\1/p' build/soong/rust/config/global.go)
    base=$(sed -n 's/.*RustDefaultBase *= *"\([^"]*\)".*/\1/p' build/soong/rust/config/global.go)
    base=${base%/}
    [ -n "$base" ] || base=prebuilts/rust
    if [ -n "$v" ] && [ -d "$base/linux-x86/$v" ]; then
        for d in "$base"/*/[0-9]*.[0-9]*; do
            [ -L "$d" ] || [ "$(basename "$d")" = "$v" ] && continue
            echo "Pruning $d (default is $v)"; rm -rf "$d"
        done
    else
        echo "::warning::Rust $v not found in $base/linux-x86, not pruning $base"
    fi
    # Whole projects go in ci/remove_unneeded.xml instead, so they are not
    # synced back. Not cts: system modules such as aconfigd-system use it.
}

# Put out/ on a zstd-compressed btrfs image (level 9: the restored out/ must fit
# next to the tree): build output compresses 2-3x,
# which is the only way it fits next to the source on the runner's disk.
setup_compressed_out() {
    mountpoint -q out && return 0
    command -v mkfs.btrfs > /dev/null || sudo apt-get install -y -qq btrfs-progs btrfs-compsize > /dev/null || return 1
    truncate -s 400G /build/out.img && mkfs.btrfs -q -f /build/out.img || return 1
    [ -d out ] && mv out out.plain
    mkdir -p out
    if ! sudo mount -o loop,compress-force=zstd:9,noatime,discard=async /build/out.img out; then
        rmdir out; [ -d out.plain ] && mv out.plain out; rm -f /build/out.img; return 1
    fi
    sudo chown "$(id -u):$(id -g)" out
    if [ -d out.plain ]; then
        echo "Moving existing out/ ($(du -sh out.plain | cut -f1)) onto the compressed volume"
        cp -a out.plain/. out/ && rm -rf out.plain
    fi
}

# LineageOS writes product/etc/build-manifest.xml with `repo manifest -r`, which
# needs the git history ci/sync.sh strips. Answer that one call from the
# revisions recorded during the sync; everything else goes to the real repo.
shim_repo_manifest() {
    local real=.repo/repo/repo.real
    [ -e "$real" ] || mv .repo/repo/repo "$real"
    cat > .repo/repo/repo <<'SHIM'
#!/usr/bin/env python3
# CI shim, see ci/build.sh: pinned manifest without git history
import os, sys
from xml.sax.saxutils import quoteattr
if sys.argv[1:] == ["manifest", "-o", "-", "-r"]:
    print('<?xml version="1.0" encoding="UTF-8"?>')
    print("<manifest>")
    with open("/build/revisions.txt") as f:
        for line in sorted(f):
            path, _, rev = line.strip().partition(" ")
            if path and rev:
                print(f"  <project path={quoteattr(path)} name={quoteattr(path)} revision={quoteattr(rev)} />")
    print("</manifest>")
    sys.exit(0)
real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "repo.real")
os.execv(sys.executable, [sys.executable, real] + sys.argv[1:])
SHIM
    chmod 755 .repo/repo/repo
}

# The disk swap file is only needed for the memory-hungry analysis; zram stays.
free_disk_swap() {
    local f
    # Packaging grows out/ by 10+ GB; that space matters more than swap now
    for f in /swapfile2 /swapfile; do
        swapon --show=NAME --noheadings | grep -qx "$f" || continue
        echo "Analysis done, dropping $f"
        sudo swapoff "$f" && sudo rm -f "$f"
    done
    df -h / | tail -1
}

# KProfiles: the Sype0 device trees ship neither the settings app nor policy for
# the driver node (the driver itself comes with the extras kernel zip). Include
# the module and add what the app needs: the type, the genfs labels and the
# grants. All of it goes into the system_ext private policy: that is compiled
# into the platform policy just like public, but a *public* type must also be
# listed in system/sepolicy/private/compat/V.v/V.v.ignore.cil, and
# treble_sepolicy_tests_for_release fails the build otherwise (run 48050157786).
# Nothing outside the platform refers to the type, so private is enough.
# Applied to the synced checkouts every attempt, so a re-sync cannot leave the
# build without it.
apply_kprofiles() {
    local dev=device/xiaomi/topaz sepol=device/xiaomi/sepolicy
    if [ -f "$dev/device.mk" ] && ! grep -q '^PRODUCT_PACKAGES += KProfiles$' "$dev/device.mk"; then
        printf '\n# KProfiles (added by CI)\nPRODUCT_PACKAGES += KProfiles\n' >> "$dev/device.mk"
    fi
    [ -d "$sepol/public" ] && [ -d "$sepol/private" ] || return 0
    # Drop the public-policy copy an earlier revision of this script wrote.
    if [ -f "$sepol/public/kprofiles.te" ]; then
        rm -f "$sepol/public/kprofiles.te"
        if [ -f "$sepol/public/genfs_contexts" ]; then
            sed -i '/kprofiles/d' "$sepol/public/genfs_contexts"
            [ -s "$sepol/public/genfs_contexts" ] || rm -f "$sepol/public/genfs_contexts"
        fi
    fi
    local changed=0
    if [ ! -f "$sepol/private/kprofiles.te" ]; then
        cat > "$sepol/private/kprofiles.te" <<'EOF'
# KProfiles driver nodes (/sys/kernel/kprofiles, module parameter auto_kp)
type sysfs_kprofiles, sysfs_type, fs_type;

# KProfiles settings app (system_ext, shared system uid)
allow system_app sysfs_kprofiles:file rw_file_perms;

# init.kprofiles.rc chowns both nodes to system
allow init sysfs_kprofiles:file { setattr };
EOF
        changed=1
    fi
    # Append only the missing KProfiles labels: Sype0 may add its own entries to
    # private/genfs_contexts later, and it must not be overwritten.
    local line
    for line in \
        'genfscon sysfs /module/kprofiles/parameters/auto_kp u:object_r:sysfs_kprofiles:s0' \
        'genfscon sysfs /kernel/kprofiles/kp_mode u:object_r:sysfs_kprofiles:s0'; do
        grep -qxF "$line" "$sepol/private/genfs_contexts" 2>/dev/null && continue
        if [ -s "$sepol/private/genfs_contexts" ] && [ -n "$(tail -c 1 "$sepol/private/genfs_contexts")" ]; then
            echo >> "$sepol/private/genfs_contexts"
        fi
        echo "$line" >> "$sepol/private/genfs_contexts"
        changed=1
    done
    if [ "$changed" = 1 ]; then
        echo "[+] KProfiles: device.mk + sepolicy patched"
    fi
}

# Local fixes kept in ci/patches/*.patch, applied on top of the synced tree.
# ci/sync.sh removes each project's .git, so git apply is used from the tree
# root (it works without a repository). A patch that was already applied is
# skipped; one that no longer applies stops preparation instead of building
# something unexpected.
apply_rom_patches() {
    local dir="$MANIFESTS_DIR/ci/patches" p
    [ -d "$dir" ] || return 0
    for p in "$dir"/*.patch; do
        [ -f "$p" ] || continue
        if git apply --reverse --check "$p" > /dev/null 2>&1; then
            echo "[=] Patch already applied: $(basename "$p")"
        elif git apply --check "$p" > /dev/null 2>&1; then
            git apply "$p" || { echo "::error::Failed to apply patch $(basename "$p")"; return 1; }
            echo "[+] Applied patch: $(basename "$p")"
        else
            echo "::error::Patch $(basename "$p") does not apply to the synced tree; refresh it in ci/patches/"
            git apply --check "$p" 2>&1 | sed 's/^/  /' || true
            return 1
        fi
    done
    return 0
}

# Light build-time customizations, rewritten on every attempt so a re-sync
# cannot drop them:
#   ci/remove_packages.txt -> listed modules are dropped from PRODUCT_PACKAGES
#                             assignments in the product makefiles that add them
#   ci/default_settings.xml -> managed resources in the SettingsProvider RRO
#                              overlay (initial values for a fresh data install)
apply_rom_tweaks() {
    local dev=device/xiaomi/topaz
    local list="$MANIFESTS_DIR/ci/remove_packages.txt"
    local settings="$MANIFESTS_DIR/ci/default_settings.xml"
    if [ -f "$list" ]; then
        python3 - "$list" <<'PY' || return 1
import pathlib, re, sys
list_path = sys.argv[1]
pkgs = []
for raw in open(list_path, encoding="utf-8"):
    line = raw.split("#", 1)[0].strip()
    if not line:
        continue
    if not re.fullmatch(r"[A-Za-z0-9_.+-]+", line):
        sys.exit("invalid package name in %s: %r" % (list_path, line))
    if line not in pkgs:
        pkgs.append(line)
remove = set(pkgs)
# Product config files in this tree that can add modules to the image.
roots = [
    "build/make/target/product",
    "vendor/lineage/config",
    "vendor/crdroid/config",
    "device/xiaomi/topaz",
    "vendor/xiaomi/topaz",
    "hardware/dolby",
    "vendor/bcr",
]
assign = re.compile(r"^([ \t]*)(PRODUCT_PACKAGES[A-Za-z0-9_]*)[ \t]*(\+=|:=|\?=|=)(.*)$")
def strip_comment(s):
    return s.split("#", 1)[0]
changed = []
for root in roots:
    base = pathlib.Path(root)
    if not base.is_dir():
        continue
    for mk in sorted(base.rglob("*.mk")):
        lines = mk.read_text(encoding="utf-8").splitlines(True)
        out = []
        i = 0
        file_edited = False
        while i < len(lines):
            m = assign.match(lines[i].rstrip("\r\n"))
            if not m:
                out.append(lines[i])
                i += 1
                continue
            start = i
            indent, var, op, rest = m.groups()
            rhs = rest
            block = []
            cont = rhs.rstrip().endswith("\\")
            if cont:
                rhs = rhs.rstrip()[:-1]
            block.append(rhs)
            i += 1
            while cont and i < len(lines):
                raw = lines[i].rstrip("\r\n")
                cont = raw.rstrip().endswith("\\")
                if cont:
                    raw = raw.rstrip()[:-1]
                block.append(raw)
                i += 1
            raw_lines = lines[start:i]
            tokens = []
            block_changed = False
            for part in block:
                for tok in strip_comment(part).split():
                    if tok in remove:
                        block_changed = True
                    else:
                        tokens.append(tok)
            if not block_changed:
                out.extend(raw_lines)
                continue
            file_edited = True
            if not tokens:
                if op != "+=":
                    out.append("%s%s %s\n" % (indent, var, op))
                continue
            if len(tokens) == 1:
                out.append("%s%s %s %s\n" % (indent, var, op, tokens[0]))
            else:
                out.append("%s%s %s \\\n" % (indent, var, op))
                for j, tok in enumerate(tokens):
                    out.append("    %s%s\n" % (tok, " \\" if j < len(tokens) - 1 else ""))
        if file_edited:
            mk.write_text("".join(out), encoding="utf-8")
            changed.append(str(mk))
print("[+] ROM debloat: %s%s" % (
    " ".join(pkgs) if pkgs else "none",
    (" (%d file(s))" % len(changed)) if changed else ""))
PY
    else
        echo "::warning::ci/remove_packages.txt missing, skipping debloat"
    fi
    if [ -f "$settings" ]; then
        local target="$dev/overlay/SettingsProviderTopaz/res/values/defaults.xml"
        if [ -f "$target" ]; then
            python3 - "$target" "$settings" <<'PY' || return 1
import re, sys, xml.etree.ElementTree as ET
target_path, snippet_path = sys.argv[1], sys.argv[2]
snippet = open(snippet_path, encoding="utf-8").read()
try:
    root = ET.fromstring(snippet)
except ET.ParseError as exc:
    sys.exit("ci/default_settings.xml is not valid XML: %s" % exc)
if root.tag != "resources":
    sys.exit("ci/default_settings.xml: root element must be <resources>")
entries = []
for child in root:
    name = child.get("name")
    if not name or not re.fullmatch(r"[A-Za-z0-9_.]+", name):
        sys.exit("ci/default_settings.xml: entry needs a valid name")
    entries.append((child.tag, name))
m = re.search(r"<resources\b[^>]*>(.*?)</resources>\s*$", snippet, flags=re.S)
inner = m.group(1) if m else ""
orig = open(target_path, encoding="utf-8").read()
text = re.sub(r"[ \t]*<!-- BEGIN CI defaults \(ci/default_settings\.xml\) -->.*?<!-- END CI defaults -->\n?", "", orig, flags=re.S)
for tag, name in entries:
    pat = r"[ \t]*<%s\b[^>]*\bname=\"%s\"[^>]*(?:/>|>.*?</%s>)[ \t]*\n?" % (re.escape(tag), re.escape(name), re.escape(tag))
    text = re.sub(pat, "", text, flags=re.S)
if entries:
    block = ["    <!-- BEGIN CI defaults (ci/default_settings.xml) -->"]
    for ln in inner.splitlines():
        if ln.strip():
            block.append(ln if ln.startswith("    ") else "    " + ln.strip())
    block.append("    <!-- END CI defaults -->")
    text = re.sub(r"\n*[ \t]*</resources>\s*$", "\n" + "\n".join(block) + "\n</resources>\n", text, count=1)
try:
    ET.fromstring(text)
except ET.ParseError as exc:
    sys.exit("merged %s is not valid XML: %s" % (target_path, exc))
if text != orig:
    open(target_path, "w", encoding="utf-8").write(text)
print("[+] Default settings: %d resource(s)" % len(entries))
PY
        else
            echo "::warning::$target not found, skipping default settings"
        fi
    fi
    return 0
}


exec 3>&1 4>&2
exec > >(tee -a /build/prep.log) 2>&1
echo "== preparation, attempt ${ATTEMPT:-1} $(date -u +%T)"
# The real repo is needed while preparing (repo list/sync read their own
# launcher), the shim only for the build itself
[ -e .repo/repo/repo.real ] && mv -f .repo/repo/repo.real .repo/repo/repo
prune_tree
setup_compressed_out || echo "::warning::Could not set up compressed out/, continuing without it"
# Keep room for packing out/ even when the build fills the disk.
[ -f /build/ballast ] || fallocate -l 2500M /build/ballast
if [ ! -f /tmp/state-restored ]; then
    touch /tmp/state-restored
    cp "$MANIFESTS_DIR/ci/state.sh" /build/ci-state.sh
    /build/ci-state.sh restore
fi
df -h /build out | tail -2

# Projects dropped from the CI manifest after the tree was synced still sit on disk.
for path in $(sed -n 's/.*<remove-project path="\([^"]*\)".*/\1/p' "$MANIFESTS_DIR/ci/remove_unneeded.xml"); do
    [ -e "$path" ] && { echo "Removing $path (dropped in ci/remove_unneeded.xml)"; rm -rf "$path"; }
done

# Projects added back to the manifest after the tree was synced are missing on disk.
missing=$(repo list --all -p | while read -r path; do [ -e "$path" ] || echo "$path"; done)
if [ -n "$missing" ]; then
    echo "Syncing missing projects:" $missing
    repo sync -c --force-sync --no-clone-bundle --no-tags $missing < /dev/null
fi

echo "cts present: $([ -d cts ] && echo yes || echo no)"
apply_rom_patches || { echo "::error::Preparation failed: fix ci/patches/ in the manifest repo"; exit 1; }
apply_kprofiles
apply_rom_tweaks || { echo "::error::Preparation failed: check ci/remove_packages.txt and ci/default_settings.xml"; exit 1; }
shim_repo_manifest
exec 1>&3 2>&4 3>&- 4>&-

[ -f /tmp/heads.old ] || project_heads > /tmp/heads.old
[ -f /tmp/entries.old ] || project_entries > /tmp/entries.old
attempt=${ATTEMPT:-1}
while :; do
    left=$(minutes_left)
    [ "$left" -gt 5 ] || { rc=124; break; }
    echo "=== Attempt $attempt, building for at most ${left}m"
    (
        set +u  # envsetup.sh is not nounset-clean
        # Emulator/cuttlefish host tools reference prebuilts dropped in ci/remove_unneeded.xml.
        export ALLOW_MISSING_DEPENDENCIES=true
        # Siso (the default from Android 17 on) only writes its build state on a
        # clean exit, and soong_ui kills it 3s after the time budget interrupt,
        # so the next run rebuilt everything. Ninja logs every finished step.
        export SOONG_NINJA=ninja
        source build/envsetup.sh
        breakfast "$DEVICE" "$VARIANT" || exit 1
        # Analysis (Soong/Kati) first, while the disk swap file is there; the
        # build after it needs the disk space more than the swap
        ensure_disk_swap
        limit_soong_memory
        timeout --signal=INT --kill-after=2m "${left}m" m --skip-ninja "$TARGET" || exit $?
        free_disk_swap
        # The saved build outputs were left out for the analysis (ci/state.sh)
        /build/ci-state.sh restore_bulk || exit 3
        # A resumed out/ should leave little to do; show why ninja disagrees.
        ls -l --time-style=full-iso out/.ninja_log out/.ninja_deps 2>&1
        ls -l --time-style=full-iso out/soong/api_levels.json out/soong/framework.aidl \
            out/soong/ndk/sysroot/usr/include/android/api-level.h 2>&1 || true
        ninja_bin=prebuilts/build-tools/linux-x86/bin/ninja
        combined=$(ls out/combined-*.ninja 2>/dev/null | head -1)
        if [ -x "$ninja_bin" ] && [ -n "$combined" ]; then
            timeout 10m "$ninja_bin" -f "$combined" -n -d explain "$TARGET" 2>&1 |
                awk '
                    /^ninja explain: / {
                        line = substr($0, 16)
                        if (line ~ /^output .* doesn.t exist/) k = "missing output"
                        else if (line ~ /^output .* older than most recent input/) k = "output older than input"
                        else if (line ~ /^recorded mtime of .* older than most recent input/) k = "recorded mtime older than input"
                        else if (line ~ /command line changed/) k = "command line changed"
                        else if (line ~ /^deps for /) k = "deps"
                        else if (line ~ /restat/) k = "restat"
                        else k = "other"
                        n[k]++
                        if (shown[k]++ < 2) sample[k] = sample[k] "    " line "\n"
                    }
                    END {
                        print "ninja explain summary:"
                        for (k in n) printf "  %6d %s\n", n[k], k
                        for (k in sample) printf "  sample (%s):\n%s", k, sample[k]
                    }
                ' || true
        fi
        # A full disk kills the runner before out/ can be saved: stop the build
        # first, the interrupt is then saved like a timeout. Checked often, the
        # compressed out/ volume can eat the last few GB within a minute.
        ( while sleep 10; do
            a=$(df -BM --output=avail / | tail -1 | tr -dc 0-9)
            if [ "${a:-0}" -lt 3072 ]; then
                echo "Only ${a}M left on the disk, stopping the build to save out/"
                touch /build/disk-stop
                pkill -INT -f soong_ui
                break
            fi
        done ) &
        guard=$!
        start=$(date +%s)
        timeout --signal=INT --kill-after=2m "$(minutes_left)m" m "$TARGET" -j"$(nproc)"
        rc=$?
        echo $(( ($(date +%s) - start) / 60 )) > /build/ninja-minutes
        kill "$guard" 2>/dev/null
        exit $rc
    ) 2>&1 | tee /build/build.log
    rc=${PIPESTATUS[0]}
    df -h /build | tail -1
    [ "$rc" = 0 ] && { publish_status "$attempt" 0 success; break; }
    if [ -f /build/disk-stop ]; then
        echo "::warning::Build stopped with the disk nearly full; saving out/."
        break
    fi
    if [ "$rc" = 124 ] || [ "$rc" = 130 ]; then
        echo "::warning::Build stopped at the time budget; saving out/ so the next run continues."
        break
    fi
    cp /build/build.log "/build/build-attempt$attempt.log"
    if [ "$WAIT_FOR_FIX" != true ]; then publish_status "$attempt" "$rc" failed; break; fi
    publish_status "$attempt" "$rc" waiting-for-fix
    head=$(manifest_head)
    wait_for_fix "$head" || break
    resync_changed || { publish_status "$attempt" "$rc" resync-failed; break; }
    attempt=$((attempt + 1))
    publish_status "$attempt" "" building
    # Continue with the freshly pushed version of this script.
    cp "$MANIFESTS_DIR/ci/build.sh" "/build/ci-build-$attempt.sh"
    ATTEMPT=$attempt exec "/build/ci-build-$attempt.sh"
done
# For the workflow's decision to start the next run (build.yml)
ninja_min=$(cat /build/ninja-minutes 2>/dev/null || echo 0)
progress=$(grep -oE '^\[ *[0-9]+% [0-9]+/[0-9]+' /build/build.log 2>/dev/null | tail -1 | sed 's/^\[ *//')
st=none
if [ "$rc" != 0 ]; then
    rm -f /build/ballast
    # Keep the ninja logs compact under the full manifest. The Soong analysis
    # builds a bootstrap manifest, and ninja's automatic deps-log recompaction
    # there drops the entries of the main build's edges (clang, rustc, ...), so
    # the next run had to rebuild tens of thousands of them.
    if [ ! -f /build/no-save-state ] && [ ! -f /build/bulk-pending ]; then
        ninja_bin=prebuilts/build-tools/linux-x86/bin/ninja
        combined=$(ls out/combined-*.ninja 2>/dev/null | head -1)
        if [ -x "$ninja_bin" ] && [ -n "$combined" ]; then
            echo "Compacting the ninja logs before saving the state"
            start=$(date +%s)
            timeout 10m "$ninja_bin" -f "$combined" -t recompact ||
                echo "::warning::ninja recompact failed, saving the uncompacted state"
            echo "ninja recompact took $(( $(date +%s) - start ))s"
        fi
    fi
    publish_status "$attempt" "$rc" saving-state
    if /build/ci-state.sh save; then st=state-saved; else st=state-save-failed; fi
    # Free the disk so the ccache can still be saved.
    mountpoint -q out && sudo umount out && rm -f /build/out.img
    publish_status "$attempt" "$rc" "$st"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        echo "state=${st#state-}"
        echo "ninja_min=$ninja_min"
        echo "progress=$progress"
        echo "disk_stop=$([ -f /build/disk-stop ] && echo true || echo false)"
    } >> "$GITHUB_OUTPUT"
fi
exit "$rc"
