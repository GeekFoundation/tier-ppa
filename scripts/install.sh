#!/usr/bin/env bash
# Install tierd from the Geek Foundation PPA.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/GeekFoundation/tier-ppa/main/scripts/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/GeekFoundation/tier-ppa/main/scripts/install.sh | bash -s -- --unattended-upgrade
#   curl -fsSL https://raw.githubusercontent.com/GeekFoundation/tier-ppa/main/scripts/install.sh | bash -s -- --preset=validator
#   curl -fsSL https://raw.githubusercontent.com/GeekFoundation/tier-ppa/main/scripts/install.sh | bash -s -- --preset=validator --unattended-upgrade
#
# Options:
#   --preset=<name>        Node config preset: client (default) or validator.
#                          Applied to /etc/tier/tierd.toml only if that file
#                          did not exist before this run; an existing config is
#                          never changed (a warning is printed if its preset
#                          differs from the requested one).
#   --unattended-upgrade   Also configure Ubuntu's unattended-upgrades to keep
#                          tierd updated automatically.
#
# Re-running this script is safe: already-completed steps are skipped.

set -euo pipefail

PPA="geekfoundation/tier"
PACKAGE="tierd"
PRESET="client"
PRESET_EXPLICIT=false
AUTO_UPGRADE=false

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
for arg in "$@"; do
    case "$arg" in
        --unattended-upgrade)
            AUTO_UPGRADE=true
            ;;
        --preset=client|--preset=validator)
            PRESET="${arg#--preset=}"
            PRESET_EXPLICIT=true
            ;;
        --preset=*)
            echo "error: unknown preset '${arg#--preset=}'; valid values: client, validator" >&2
            exit 1
            ;;
        *)
            echo "error: unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
_ppa_owner="${PPA%%/*}"
_ppa_name="${PPA#*/}"

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "error: run as root or with sudo" >&2
        exit 1
    fi
}

step() { echo "==> $*"; }
skip() { echo "    (skip) $*"; }

# Print the value of the top-level `preset` key, or nothing if it is not set.
config_preset() {
    sed -n '/^[[:space:]]*\[/q; s/^[[:space:]]*preset[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$1"
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
need_root

if ! grep -qi "ubuntu" /etc/os-release 2>/dev/null; then
    echo "error: this script requires Ubuntu" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Step 1: add-apt-repository if the PPA source is not yet present
# ---------------------------------------------------------------------------
# compgen -G succeeds if the glob matches anything. Do not use `ls a b | grep`:
# only one of the two formats exists, so ls fails and pipefail hides the match.
ppa_list="/etc/apt/sources.list.d/${_ppa_owner}-ubuntu-${_ppa_name}-*.list"
ppa_sources="/etc/apt/sources.list.d/${_ppa_owner}-ubuntu-${_ppa_name}-*.sources"

if compgen -G "$ppa_list" >/dev/null || compgen -G "$ppa_sources" >/dev/null; then
    skip "PPA ppa:${PPA} already added"
else
    step "Adding PPA ppa:${PPA}"
    apt-get install -y --no-install-recommends software-properties-common >/dev/null
    add-apt-repository -y "ppa:${PPA}"
    apt-get update -qq
fi

# ---------------------------------------------------------------------------
# Step 2: install the package
# ---------------------------------------------------------------------------
CONFIG_DST="/etc/tier/tierd.toml"
# Presets sit beside the template; releases before 0.9 put them in the doc dir
# (which minimized images leave out).
CONFIG_SRC="/usr/share/tier/tierd.${PRESET}.toml"
if [ ! -f "$CONFIG_SRC" ] && [ -f "/usr/share/doc/${PACKAGE}/tierd.${PRESET}.toml" ]; then
    CONFIG_SRC="/usr/share/doc/${PACKAGE}/tierd.${PRESET}.toml"
fi

# The package creates its own $CONFIG_DST (preset "client") on a first install,
# so whether the operator already had a config must be recorded before installing.
CONFIG_EXISTED=false
if [ -e "$CONFIG_DST" ]; then
    CONFIG_EXISTED=true
fi

if dpkg-query -W -f='${Status}' "$PACKAGE" 2>/dev/null | grep -q "install ok installed"; then
    skip "$PACKAGE is already installed ($(dpkg-query -W -f='${Version}' "$PACKAGE"))"
else
    step "Installing $PACKAGE"
    # Keep an existing config without asking: under `curl | bash` stdin is this
    # script, so a dpkg conffile prompt would read its answer from the script.
    apt-get install -y -o Dpkg::Options::=--force-confold "$PACKAGE"
fi

# ---------------------------------------------------------------------------
# Step 3: apply config preset
# Replaces the default config that the package has just created. A config that
# existed before this run is never overwritten, so re-runs are safe. If the
# packaged default already has the requested preset it is left untouched.
# ---------------------------------------------------------------------------
step "Applying preset '${PRESET}'"

if [ "$CONFIG_EXISTED" = true ]; then
    skip "$CONFIG_DST already exists — not overwritten"
elif [ -f "$CONFIG_DST" ] && [ "$(config_preset "$CONFIG_DST")" = "$PRESET" ]; then
    skip "the packaged $CONFIG_DST already uses preset '${PRESET}'"
elif [ ! -f "$CONFIG_SRC" ]; then
    echo "error: preset file not found: $CONFIG_SRC" >&2
    echo "       the installed package version may not support this preset" >&2
    exit 1
else
    mkdir -p "$(dirname "$CONFIG_DST")"
    cp "$CONFIG_SRC" "$CONFIG_DST"
    echo "    wrote $CONFIG_DST (from preset '${PRESET}')"
fi

# ---------------------------------------------------------------------------
# Step 4 (optional): configure unattended-upgrades
# ---------------------------------------------------------------------------
UPGRADE_CONF="/etc/apt/apt.conf.d/51${_ppa_owner}-${_ppa_name}"

if [ "$AUTO_UPGRADE" = true ]; then
    if [ -f "$UPGRADE_CONF" ]; then
        skip "unattended-upgrades already configured ($UPGRADE_CONF)"
    else
        step "Enabling unattended-upgrades for ppa:${PPA}"

        apt-get install -y --no-install-recommends unattended-upgrades >/dev/null

        # Derive the apt Origin label from the InRelease file so we never
        # hardcode it (the label is set by Launchpad and may differ from
        # the PPA slug in edge cases).
        origin=$(grep "^Origin:" \
            /var/lib/apt/lists/ppa.launchpadcontent.net_${_ppa_owner}_${_ppa_name}_ubuntu_dists_*_InRelease \
            2>/dev/null | head -n1 | awk '{print $2}' || true)

        if [ -z "$origin" ]; then
            echo "error: could not determine apt Origin for ppa:${PPA}" >&2
            echo "       run 'apt-get update' and retry" >&2
            exit 1
        fi

        series=$(. /etc/os-release && echo "$VERSION_CODENAME")

        cat > "$UPGRADE_CONF" <<EOF
// Auto-generated by the tierd install script. Remove this file to disable
// automatic updates for tierd.
Unattended-Upgrade::Allowed-Origins {
    "${origin}:${series}";
};
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
        echo "    configured: $UPGRADE_CONF"
        echo "    origin: ${origin}:${series}"
    fi
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo
echo "tierd $(dpkg-query -W -f='${Version}' "$PACKAGE") is installed."
# Report what the config file says, not what was requested.
actual_preset=$(config_preset "$CONFIG_DST")
echo "Preset: ${actual_preset:-not set} (from $CONFIG_DST)"
if [ "$PRESET_EXPLICIT" = true ] && [ "$actual_preset" != "$PRESET" ]; then
    echo "warning: requested preset '${PRESET}' was NOT applied: the config already existed." >&2
    echo "         To switch, set preset = \"${PRESET}\" in $CONFIG_DST and restart tierd." >&2
fi
if [ "$AUTO_UPGRADE" = true ]; then
    echo "Automatic updates: enabled (unattended-upgrades)"
else
    echo "Automatic updates: disabled"
fi
echo
echo "Review /etc/tier/tierd.toml if needed, then:"
echo "  systemctl start tierd"
