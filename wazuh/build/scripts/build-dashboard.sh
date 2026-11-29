#!/usr/bin/env bash
# Builds the wazuh-dashboard .deb from YOUR forks.
# Used manually on the build VM and by the build-wazuh Jenkins job.
#
# Settings (environment variables, all optional):
#   GH             GitHub base URL of the forks   (default https://github.com/jainil2111)
#   DASHBOARD_REF  ref of wazuh-dashboard                     (default v4.14.10)
#   PLUGINS_REF    ref of wazuh-dashboard-plugins             (default v4.14.10)
#   SECURITY_REF   ref of wazuh-security-dashboards-plugin    (default v4.14.10)
#                  A ref can be a branch, tag or full commit SHA.
#   WORKDIR        where sources are fetched and built        (default $HOME/dashboard-build)
#   OUT            where the final .deb is copied             (default $WORKDIR/out)
#   REVISION       package revision                           (default 1)
#   CLEAN          1 = wipe untracked files incl. node_modules before building (slow, fully fresh)
#   SKIP_PLATFORM  1 = reuse an existing target/opensearch-dashboards-*.tar.gz (skip step 3a, saves ~1h)
#   FORCE_REBUILD  true = ignore the plugin caches below and rebuild everything (they are refreshed)
#   CACHE_DIR      where built plugin zips + installed OpenSearch plugins are cached (default $WORKDIR/.cache)
#
# Speed-ups (lab only, your forks are not changed):
#   - a repo already at the requested commit is not fetched again
#   - each plugin zip (security, wazuh-core, wazuh-check-updates, main) is cached by the commits it
#     depends on, so only changed plugins are rebuilt; plugin node_modules are kept between builds
#   - dashboard-packaging.patch is applied to the packaging scripts at build time: no repeated
#     compress/extract of the whole tree, OpenSearch plugins cached, no strip/dwz/timestamp
#     normalising, fast xz level for the .deb
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$SCRIPT_DIR/dashboard-packaging.patch"

GH="${GH:-https://github.com/jainil2111}"
DASHBOARD_REF="${DASHBOARD_REF:-v4.14.10}"
PLUGINS_REF="${PLUGINS_REF:-v4.14.10}"
SECURITY_REF="${SECURITY_REF:-v4.14.10}"
WORKDIR="${WORKDIR:-$HOME/dashboard-build}"
OUT="${OUT:-$WORKDIR/out}"
REVISION="${REVISION:-1}"
CLEAN="${CLEAN:-0}"
SKIP_PLATFORM="${SKIP_PLATFORM:-0}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
CACHE_DIR="${CACHE_DIR:-$WORKDIR/.cache}"
RECIPE=1          # bump to invalidate all plugin caches after changing how plugins are built

DASH="$WORKDIR/wazuh-dashboard"
PLUGINS_SRC="$WORKDIR/wazuh-dashboard-plugins"
SECURITY_SRC="$WORKDIR/wazuh-security-dashboards-plugin"
PKG="$WORKDIR/packages"
YARN_CACHE="$HOME/.cache/yarn-dashboard"

# step "<name>": print a header, and how long the previous step took
STEP_NAME="" STEP_T=$SECONDS
took() { [ -z "$STEP_NAME" ] || printf -- '--- took %dm%02ds: %s\n' $(( (SECONDS-STEP_T)/60 )) $(( (SECONDS-STEP_T)%60 )) "$STEP_NAME"; }
step() { took; STEP_NAME="$*"; STEP_T=$SECONDS; echo; echo "=== $* ==="; }
trap 'took; echo "=== total $((SECONDS/60))m$((SECONDS%60))s ==="' EXIT
h() { sha256sum | cut -c1-16; }      # short hash of stdin, for cache keys

# fetch <repo-name> <ref> <dir>: shallow-fetch exactly one ref into <dir>
fetch() {
    local repo=$1 ref=$2 dir=$3
    mkdir -p "$dir"
    # Check for $dir/.git itself: "git rev-parse" would also find a PARENT repo (e.g. the Jenkins workspace)
    [ -d "$dir/.git" ] || git -C "$dir" init --quiet
    if [[ $ref =~ ^[0-9a-f]{40}$ ]] && [ "$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || true)" = "$ref" ]; then
        # Already at this exact commit: only undo local edits (e.g. the packaging patch of the last run)
        git -C "$dir" reset --quiet --hard
        echo "$repo @ ${ref:0:7}  (already checked out, not fetched)"
    else
        git -C "$dir" remote remove origin 2>/dev/null || true
        git -C "$dir" remote add origin "$GH/$repo.git"
        git -C "$dir" fetch --quiet --depth 1 origin "$ref"
        git -C "$dir" checkout --quiet --force FETCH_HEAD
        echo "$repo @ $(git -C "$dir" rev-parse --short HEAD)  (ref: $ref)"
    fi
    if [ "$CLEAN" = "1" ]; then git -C "$dir" clean -fdxq; fi
}

step "1. Fetch sources from $GH"
mkdir -p "$WORKDIR" "$OUT" "$YARN_CACHE"
fetch wazuh-dashboard                  "$DASHBOARD_REF" "$DASH"
fetch wazuh-dashboard-plugins          "$PLUGINS_REF"   "$PLUGINS_SRC"
fetch wazuh-security-dashboards-plugin "$SECURITY_REF"  "$SECURITY_SRC"

step "2. Remove plugins from previous runs (they must NOT be present during bootstrap)"
if [ "$SKIP_PLATFORM" = "1" ] && ls "$DASH"/target/opensearch-dashboards-*-linux-x64.tar.gz >/dev/null 2>&1; then
    echo "SKIP_PLATFORM=1: reusing $(ls "$DASH"/target/opensearch-dashboards-*-linux-x64.tar.gz)"
else
    SKIP_PLATFORM=0
    rm -rf "$DASH/target"
fi
for p in main wazuh-core wazuh-check-updates wazuh-security-dashboards-plugin; do
    if [ "$SKIP_PLATFORM" = "1" ] && [ "$CLEAN" != "1" ] && [ -d "$DASH/plugins/$p/node_modules" ]; then
        # No bootstrap this time: keep node_modules so "yarn" only has to check it
        find "$DASH/plugins/$p" -mindepth 1 -maxdepth 1 ! -name node_modules -exec rm -rf {} +
    else
        rm -rf "$DASH/plugins/$p"
    fi
done
NODE="$(cat "$DASH/.nvmrc")"
OSD_VERSION="$(grep -m1 '"version"' "$DASH/package.json" | sed -E 's/.*"version": *"([^"]+)".*/\1/')"
echo "OpenSearch Dashboards version: $OSD_VERSION"
echo "Node $NODE (plugins repo .nvmrc: $(cat "$PLUGINS_SRC/.nvmrc" 2>/dev/null || echo n/a))"

# run_node "<commands>": run commands in the node container, in wazuh-dashboard.
# Runs as YOUR user (not root): OpenSearch Dashboards refuses to build as root.
run_node() {
    docker run --rm \
        --user "$(id -u):$(id -g)" \
        -v "$DASH:/w" -v "$YARN_CACHE:/yarn-cache" \
        -w /w \
        -e HOME=/tmp/home \
        -e YARN_CACHE_FOLDER=/yarn-cache \
        -e YARN_NETWORK_TIMEOUT=600000 \
        -e CYPRESS_INSTALL_BINARY=0 \
        -e PUPPETEER_SKIP_DOWNLOAD=true \
        -e PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true \
        -e CHROMEDRIVER_SKIP_DOWNLOAD=true \
        -e GECKODRIVER_SKIP_DOWNLOAD=true \
        -e NODE_OPTIONS=--max-old-space-size=6144 \
        -e OPENSEARCH_DASHBOARDS_VERSION="$OSD_VERSION" \
        "node:$NODE" bash -euxc "
            mkdir -p /tmp/home
            npm config set prefix /tmp/home/.npm-global
            npm i -g yarn@1.22.22 >/dev/null
            export PATH=/tmp/home/.npm-global/bin:\$PATH
            yarn --version
            git config --global --add safe.directory '*'
            $1
        "
}

step "3a. Bootstrap + build the dashboard platform in node:$NODE (longest step)"
if [ "$SKIP_PLATFORM" = "1" ]; then
    echo "skipped (SKIP_PLATFORM=1)"
else
    run_node "yarn osd bootstrap && yarn build-platform --linux --skip-os-packages --release"
fi

step "3b. Place your plugins inside wazuh-dashboard/plugins"
for p in main wazuh-core wazuh-check-updates; do
    mkdir -p "$DASH/plugins/$p" && cp -a "$PLUGINS_SRC/plugins/$p/." "$DASH/plugins/$p/"
done
mkdir -p "$DASH/plugins/wazuh-security-dashboards-plugin"
cp -a "$SECURITY_SRC/." "$DASH/plugins/wazuh-security-dashboards-plugin/"

step "3c. Build the security plugin and the Wazuh plugins (only those that changed)"
# Cache key of each plugin zip = everything it is built from: the platform (wazuh-dashboard commit,
# Node, OSD version) + its own source + the plugins it imports (main -> core + check-updates,
# check-updates -> core) + the top-level files of the plugins repo
PLUG_CACHE="$CACHE_DIR/plugins"
BASE_KEY="r$RECIPE $(git -C "$DASH" rev-parse HEAD) node$NODE osd$OSD_VERSION"
ptree() { git -C "$PLUGINS_SRC" rev-parse "HEAD:plugins/$1"; }
PROOT="$(git -C "$PLUGINS_SRC" ls-tree HEAD | grep -v $'\tplugins$' | h)"
declare -A KEY ZIP
KEY[wazuh-security-dashboards-plugin]="$(echo "$BASE_KEY $(git -C "$SECURITY_SRC" rev-parse HEAD)" | h)"
KEY[wazuh-core]="$(echo "$BASE_KEY $PROOT $(ptree wazuh-core)" | h)"
KEY[wazuh-check-updates]="$(echo "$BASE_KEY $PROOT $(ptree wazuh-core) $(ptree wazuh-check-updates)" | h)"
KEY[main]="$(echo "$BASE_KEY $PROOT $(ptree wazuh-core) $(ptree wazuh-check-updates) $(ptree main)" | h)"
ZIP[wazuh-security-dashboards-plugin]='security-dashboards-*.zip'
ZIP[wazuh-core]='wazuhCore-*.zip'
ZIP[wazuh-check-updates]='wazuhCheckUpdates-*.zip'
ZIP[main]='wazuh-*.zip'
PLUGIN_ORDER="wazuh-security-dashboards-plugin wazuh-core wazuh-check-updates main"

TODO=""
for p in $PLUGIN_ORDER; do
    c="$PLUG_CACHE/$p/${KEY[$p]}"
    if [ "$FORCE_REBUILD" != "true" ] && [ -f "$c/.complete" ] && compgen -G "$c/${ZIP[$p]}" >/dev/null; then
        mkdir -p "$DASH/plugins/$p/build"
        cp "$c"/${ZIP[$p]} "$DASH/plugins/$p/build/"
        touch "$c"
        echo "[cache] $p: HIT (${KEY[$p]}) - not rebuilt"
    else
        TODO="$TODO $p"
        echo "[cache] $p: miss (${KEY[$p]}) - building"
    fi
done
if [ -n "$TODO" ]; then
    CMDS=""
    for p in $TODO; do CMDS="$CMDS (cd plugins/$p && yarn && yarn build);"; done
    run_node "$CMDS"
    for p in $TODO; do
        c="$PLUG_CACHE/$p/${KEY[$p]}"
        rm -rf "$c.tmp" && mkdir -p "$c.tmp"
        cp "$DASH/plugins/$p/build/"${ZIP[$p]} "$c.tmp/"
        touch "$c.tmp/.complete"
        rm -rf "$c" && mv "$c.tmp" "$c"
        # keep the 3 most recently used versions of each plugin
        ls -1dt "$PLUG_CACHE/$p"/*/ 2>/dev/null | tail -n +4 | xargs -r rm -rf || true
        echo "[cache] $p: stored (${KEY[$p]})"
    done
fi

step "4. Create the 3 zip packages"
for z in "$DASH"/target/opensearch-dashboards-*-linux-x64.tar.gz \
         "$DASH"/plugins/wazuh-security-dashboards-plugin/build/security-dashboards-*.zip \
         "$DASH"/plugins/main/build/wazuh-*.zip \
         "$DASH"/plugins/wazuh-core/build/wazuhCore-*.zip \
         "$DASH"/plugins/wazuh-check-updates/build/wazuhCheckUpdates-*.zip; do
    [ -f "$z" ] || { echo "MISSING build output: $z"; exit 1; }
done
rm -rf "$PKG" && mkdir -p "$PKG" && cd "$PKG"
# -0 = store only: the contents are already compressed (.tar.gz / .zip)
zip -q -0 -r -j dashboard-package.zip "$DASH"/target/opensearch-dashboards-*-linux-x64.tar.gz
zip -q -0 -r -j security-package.zip  "$DASH"/plugins/wazuh-security-dashboards-plugin/build/security-dashboards-*.zip
zip -q -0 -r -j wazuh-package.zip     "$DASH"/plugins/wazuh-check-updates/build/wazuhCheckUpdates-*.zip \
                                      "$DASH"/plugins/main/build/wazuh-*.zip \
                                      "$DASH"/plugins/wazuh-core/build/wazuhCore-*.zip
ls -lh

step "5. Version stamp from your 3 commits (dashboard-plugins-security)"
SHA="$(git -C "$DASH" rev-parse --short HEAD)-$(git -C "$PLUGINS_SRC" rev-parse --short HEAD)-$(git -C "$SECURITY_SRC" rev-parse --short HEAD)"
echo "$SHA"

step "6. Build the .deb (build-packages.sh + lab speed patch, runs its own containers)"
# Lab speed patch for the packaging scripts (the fetch above undoes it again on the next run)
git -C "$DASH" apply --check "$PATCH" || { echo "dashboard-packaging.patch does not apply to wazuh-dashboard @ $(git -C "$DASH" rev-parse --short HEAD): update the patch"; exit 1; }
git -C "$DASH" apply "$PATCH"
echo "applied $(basename "$PATCH")"
# Installed OpenSearch plugins only depend on the platform commit and the packaging scripts
OSP_CACHE="$CACHE_DIR/os-plugins"
OSP_KEY="$(echo "r$RECIPE $(git -C "$DASH" rev-parse HEAD) $(h < "$PATCH")" | h)"
mkdir -p "$OSP_CACHE"
if [ "$FORCE_REBUILD" = "true" ]; then rm -f "$OSP_CACHE/$OSP_KEY.tar"; fi
if [ -f "$OSP_CACHE/$OSP_KEY.tar" ]; then touch "$OSP_CACHE/$OSP_KEY.tar"; echo "[cache] OpenSearch plugins: HIT ($OSP_KEY)"; else echo "[cache] OpenSearch plugins: miss ($OSP_KEY) - downloading"; fi
# keep the 2 newest entries
ls -1t "$OSP_CACHE"/*.tar 2>/dev/null | tail -n +3 | xargs -r rm -f || true
cd "$DASH/dev-tools/build-packages"
# previous output may be root-owned (written by containers); remove it via a container if needed
rm -rf output 2>/dev/null || docker run --rm -v "$PWD:/x" debian:12-slim rm -rf /x/output
LAB_OS_PLUGINS_CACHE="$OSP_CACHE" LAB_OS_PLUGINS_KEY="$OSP_KEY" \
./build-packages.sh --commit-sha "$SHA" -r "$REVISION" --deb \
    -a "file://$PKG/wazuh-package.zip" \
    -s "file://$PKG/security-package.zip" \
    -b "file://$PKG/dashboard-package.zip"

step "7. Copy result to $OUT"
find output -name '*.deb' -exec cp -v {} "$OUT/" \;
ls -lh "$OUT"
