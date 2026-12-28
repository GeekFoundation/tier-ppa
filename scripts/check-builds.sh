#!/usr/bin/env bash
# Show Launchpad build status for tierd across all architectures.
#
# Usage: ./scripts/check-build.sh
#
# Requires: curl, jq

set -euo pipefail

PPA="geekfoundation/tier"
ppa_owner="${PPA%%/*}"
ppa_name="${PPA#*/}"
CURL="curl -fsSL --max-time 5"

for cmd in curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: '$cmd' is required but not found" >&2
        exit 1
    fi
done

fetch() { $CURL "$1" 2>/dev/null || echo '{"entries":[]}'; }

sources=$(fetch \
    "https://api.launchpad.net/1.0/~${ppa_owner}/+archive/ubuntu/${ppa_name}?ws.op=getPublishedSources&source_name=tierd")

active_vers=$(echo "$sources" \
    | jq -r '[.entries[] | select(.status == "Published" or .status == "Pending") | .source_package_version] | unique[]')

all_builds=$(fetch \
    "https://api.launchpad.net/1.0/~${ppa_owner}/+archive/ubuntu/${ppa_name}?ws.op=getBuildRecords&source_name=tierd")

# What apt would actually install right now — the Packages index is updated
# separately from the API status and may lag by several minutes after publish.
apt_available=$($CURL \
    "https://ppa.launchpadcontent.net/${ppa_owner}/${ppa_name}/ubuntu/dists/noble/main/binary-amd64/Packages.gz" \
    2>/dev/null | zcat 2>/dev/null \
    | awk '/^Package: tierd/{found=1} found && /^Version:/{print $2; exit}' \
    || true)

binaries=$(fetch \
    "https://api.launchpad.net/1.0/~${ppa_owner}/+archive/ubuntu/${ppa_name}?ws.op=getPublishedBinaries&binary_name=tierd&order_by_date=true")

# Build a JSON array: one object per active version.
versions_arr="[]"
if [ -n "$active_vers" ]; then
    while IFS= read -r ver; do
        source_status=$(echo "$sources" \
            | jq -r --arg v "$ver" '.entries[] | select(.source_package_version == $v) | .status' \
            | head -n1)
        binary_status=$(echo "$binaries" \
            | jq -r --arg v "$ver" '[.entries[] | select(.binary_package_version == $v) | .status] | first // "unknown"')
        builds=$(echo "$all_builds" \
            | jq --arg v "$ver" '[.entries[] | select(.source_package_version == $v) | {arch: .arch_tag, state: .buildstate}]')
        entry=$(jq -n --arg ver "$ver" --arg src "$source_status" --arg bin "$binary_status" --argjson b "$builds" \
            '{version: $ver, source_status: $src, binary_status: $bin, builds: $b}')
        versions_arr=$(echo "$versions_arr" | jq --argjson e "$entry" '. + [$e]')
    done <<< "$active_vers"
fi

jq -n --arg apt "${apt_available:-unknown}" --argjson versions "$versions_arr" \
    '{apt_available: $apt, versions: $versions}'
