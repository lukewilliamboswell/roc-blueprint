#!/bin/sh
set -eu

# User-level installer for Blueprint on macOS and Linux.
#
# First-time install (latest stable release):
#   curl --proto '=https' --tlsv1.2 -sSf https://lukewilliamboswell.github.io/roc-blueprint/install.sh | sh
#
# Pin a release version:
#   curl --proto '=https' --tlsv1.2 -sSf https://lukewilliamboswell.github.io/roc-blueprint/install.sh | sh -s -- --version 0.15.0
#
# Switch installed versions offline:
#   blueprint-install --use 0.14.0

RELEASES_URL="${BLUEPRINT_RELEASES_URL:-https://github.com/lukewilliamboswell/roc-blueprint/releases}"
SITE_INSTALLER_URL="${BLUEPRINT_INSTALLER_URL:-https://lukewilliamboswell.github.io/roc-blueprint/install.sh}"

DEFAULT_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
INSTALL_DIR="${BLUEPRINT_INSTALL_DIR:-$DEFAULT_DATA_HOME/blueprint}"
BIN_DIR="${BLUEPRINT_BIN_DIR:-$HOME/.local/bin}"

ACTION="install"
TARGET_VERSION="${BLUEPRINT_VERSION:-}"
if [ -n "${BLUEPRINT_USE:-}" ]; then
	ACTION="use"
	TARGET_VERSION="$BLUEPRINT_USE"
fi

usage() {
	cat <<'EOF'
Install or switch Blueprint releases without Nix or Roc.

Usage:
  install.sh [OPTIONS]
  blueprint-install [OPTIONS]

Options:
  --version <TAG>        Install and activate release TAG (default: latest stable)
  --use <TAG>            Switch to an already-installed release TAG (offline)
  --list                 List installed versions and mark the active one
  --install-dir <DIR>    Version storage directory (default: $XDG_DATA_HOME/blueprint or ~/.local/share/blueprint)
  --bin-dir <DIR>        Directory for active symlinks (default: ~/.local/bin)
  -h, --help             Show this help message

Environment variables:
  BLUEPRINT_VERSION      Default value for --version
  BLUEPRINT_USE          Default value for --use
  BLUEPRINT_INSTALL_DIR  Default value for --install-dir
  BLUEPRINT_BIN_DIR      Default value for --bin-dir
EOF
}

die() {
	printf 'blueprint-install: %s\n' "$1" >&2
	exit 1
}

validate_version() {
	case "$1" in
		""|*/*|*\\*|*..*|*[!0-9A-Za-z._-]*)
			die "invalid release version: $1"
			;;
	esac
	if ! printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$'; then
		die "invalid release version: $1 (expected X.Y.Z or X.Y.Z-rc.1)"
	fi
}

is_loopback_http() {
	case "$1" in
		http://127.0.0.1:*|http://127.0.0.1/*|http://localhost:*|http://localhost/*)
			return 0
			;;
		*)
			return 1
			;;
	esac
}

validate_url() {
	case "$1" in
		https://*)
			return 0
			;;
		http://*)
			if is_loopback_http "$1"; then
				return 0
			fi
			die "refusing non-HTTPS URL: $1"
			;;
		*)
			die "refusing unsupported URL: $1"
			;;
	esac
}

curl_fetch() {
	cf_url="$1"
	cf_dest="$2"
	validate_url "$cf_url"
	if is_loopback_http "$cf_url"; then
		curl -sSfL --retry 3 --output "$cf_dest" "$cf_url"
	else
		curl --proto '=https' --tlsv1.2 --proto-redir '=https' -sSfL --retry 3 --output "$cf_dest" "$cf_url"
	fi
}

resolve_latest_version() {
	latest_url="${RELEASES_URL%/}/latest"
	validate_url "$latest_url"
	if is_loopback_http "$latest_url"; then
		effective="$(curl -sSfL -o /dev/null -w '%{url_effective}' "$latest_url")" || die "could not resolve latest release from $latest_url"
	else
		effective="$(curl --proto '=https' --tlsv1.2 --proto-redir '=https' -sSfL -o /dev/null -w '%{url_effective}' "$latest_url")" || die "could not resolve latest release from $latest_url"
	fi
	tag="${effective##*/tag/}"
	if [ "$tag" = "$effective" ] || [ -z "$tag" ]; then
		die "could not determine latest release tag from $effective"
	fi
	tag="${tag%%\?*}"
	tag="${tag%%#*}"
	validate_version "$tag"
	printf '%s\n' "$tag"
}

detect_system() {
	os="$(uname -s)"
	arch="$(uname -m)"
	case "$os" in
		Linux) os_name="linux" ;;
		Darwin) os_name="darwin" ;;
		*) die "unsupported operating system: $os" ;;
	esac
	case "$arch" in
		x86_64|amd64) arch_name="x86_64" ;;
		aarch64|arm64) arch_name="aarch64" ;;
		*) die "unsupported architecture: $arch (Blueprint publishes x86_64 and aarch64 binaries)" ;;
	esac
	printf '%s-%s\n' "$arch_name" "$os_name"
}

sha256_file() {
	file="$1"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 "$file" | awk '{print $NF}'
	else
		die "need sha256sum, shasum, or openssl to verify SHA-256 checksums"
	fi
}

lookup_checksum() {
	sums_file="$1"
	asset="$2"
	awk -v target="$asset" '
		{
			line = $0
			sub(/\r$/, "", line)
			idx = index(line, "  ")
			if (idx == 65) {
				digest = substr(line, 1, 64)
				name = substr(line, 67)
				if (name == target && digest ~ /^[0-9a-f]+$/) {
					print digest
					exit 0
				}
			}
		}
	' "$sums_file"
}

atomic_symlink() {
	target="$1"
	link_path="$2"
	link_dir="$(dirname "$link_path")"
	mkdir -p "$link_dir"
	tmp_link="$link_dir/.$(basename "$link_path").tmp.$$"
	rm -f "$tmp_link"
	ln -s "$target" "$tmp_link"
	mv -f "$tmp_link" "$link_path"
}

active_version() {
	link_path="$BIN_DIR/blueprint"
	if [ -L "$link_path" ]; then
		target="$(readlink "$link_path" 2>/dev/null || true)"
		case "$target" in
			*/versions/*/blueprint)
				rest="${target%/blueprint}"
				printf '%s\n' "${rest##*/}"
				return 0
				;;
		esac
	fi
	if [ -f "$INSTALL_DIR/active-version" ]; then
		cat "$INSTALL_DIR/active-version"
		return 0
	fi
	return 1
}

activate_version() {
	version="$1"
	validate_version "$version"
	binary="$INSTALL_DIR/versions/$version/blueprint"
	if [ ! -f "$binary" ] || [ ! -x "$binary" ]; then
		die "blueprint $version is not installed under $INSTALL_DIR/versions/$version"
	fi
	atomic_symlink "$binary" "$BIN_DIR/blueprint"
	mkdir -p "$INSTALL_DIR"
	printf '%s\n' "$version" > "$INSTALL_DIR/.active-version.$$"
	mv -f "$INSTALL_DIR/.active-version.$$" "$INSTALL_DIR/active-version"
	printf 'Activated blueprint %s (%s -> %s)\n' "$version" "$BIN_DIR/blueprint" "$binary"
}

persist_installer() {
	pi_version="$1"
	pi_dest="$INSTALL_DIR/install.sh"
	mkdir -p "$INSTALL_DIR"
	pi_saved=""
	if [ -n "${0:-}" ] && [ -f "$0" ]; then
		pi_src_real="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
		pi_dest_real="$(cd "$INSTALL_DIR" && pwd)/install.sh"
		if [ "$pi_src_real" = "$pi_dest_real" ]; then
			pi_saved="yes"
		else
			pi_tmp="$INSTALL_DIR/.install.sh.tmp.$$"
			cp "$0" "$pi_tmp"
			chmod 755 "$pi_tmp"
			mv -f "$pi_tmp" "$pi_dest"
			pi_saved="yes"
		fi
	fi
	if [ -z "$pi_saved" ]; then
		pi_release_script="${RELEASES_URL%/}/download/$pi_version/install.sh"
		pi_tmp="$INSTALL_DIR/.install.sh.tmp.$$"
		if curl_fetch "$pi_release_script" "$pi_tmp" 2>/dev/null || curl_fetch "$SITE_INSTALLER_URL" "$pi_tmp" 2>/dev/null; then
			chmod 755 "$pi_tmp"
			mv -f "$pi_tmp" "$pi_dest"
			pi_saved="yes"
		else
			rm -f "$pi_tmp"
		fi
	fi
	if [ -n "$pi_saved" ]; then
		atomic_symlink "$pi_dest" "$BIN_DIR/blueprint-install"
	fi
}

list_versions() {
	versions_dir="$INSTALL_DIR/versions"
	if [ ! -d "$versions_dir" ]; then
		printf 'No versions installed in %s\n' "$INSTALL_DIR"
		return 0
	fi
	current="$(active_version 2>/dev/null || true)"
	found=""
	for entry in "$versions_dir"/*; do
		if [ -x "$entry/blueprint" ]; then
			ver="$(basename "$entry")"
			found="yes"
			if [ "$ver" = "$current" ]; then
				printf '* %s (active)\n' "$ver"
			else
				printf '  %s\n' "$ver"
			fi
		fi
	done
	if [ -z "$found" ]; then
		printf 'No versions installed in %s\n' "$INSTALL_DIR"
	fi
}

print_path_hint() {
	case ":${PATH:-}:" in
		*":$BIN_DIR:"*)
			return 0
			;;
	esac
	printf '\nAdd %s to your PATH to run `blueprint` directly:\n' "$BIN_DIR"
	printf '  export PATH="%s:$PATH"\n' "$BIN_DIR"
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--version)
			[ "$#" -ge 2 ] || die "--version requires a release tag"
			ACTION="install"
			TARGET_VERSION="$2"
			shift 2
			;;
		--version=*)
			ACTION="install"
			TARGET_VERSION="${1#--version=}"
			shift
			;;
		--use)
			[ "$#" -ge 2 ] || die "--use requires a release tag"
			ACTION="use"
			TARGET_VERSION="$2"
			shift 2
			;;
		--use=*)
			ACTION="use"
			TARGET_VERSION="${1#--use=}"
			shift
			;;
		--list)
			ACTION="list"
			shift
			;;
		--install-dir)
			[ "$#" -ge 2 ] || die "--install-dir requires a directory"
			INSTALL_DIR="$2"
			shift 2
			;;
		--install-dir=*)
			INSTALL_DIR="${1#--install-dir=}"
			shift
			;;
		--bin-dir)
			[ "$#" -ge 2 ] || die "--bin-dir requires a directory"
			BIN_DIR="$2"
			shift 2
			;;
		--bin-dir=*)
			BIN_DIR="${1#--bin-dir=}"
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			die "unknown option: $1 (try --help)"
			;;
	esac
done

case "$ACTION" in
	list)
		list_versions
		exit 0
		;;
	use)
		activate_version "$TARGET_VERSION"
		print_path_hint
		exit 0
		;;
esac

command -v curl >/dev/null 2>&1 || die "curl is required to download Blueprint releases"

if [ -z "$TARGET_VERSION" ]; then
	TARGET_VERSION="$(resolve_latest_version)"
else
	validate_version "$TARGET_VERSION"
fi

SYSTEM="$(detect_system)"
mkdir -p "$INSTALL_DIR"
TMP_DIR="$(mktemp -d "$INSTALL_DIR/.tmp.XXXXXX")"
cleanup() {
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

SUMS_URL="${RELEASES_URL%/}/download/$TARGET_VERSION/blueprint.sha256"
SUMS_FILE="$TMP_DIR/blueprint.sha256"
printf 'Downloading checksums for blueprint %s...\n' "$TARGET_VERSION"
curl_fetch "$SUMS_URL" "$SUMS_FILE" || die "could not download $SUMS_URL"

VERSIONED_ASSET="blueprint-${SYSTEM}-${TARGET_VERSION}"
LEGACY_ASSET="blueprint-${SYSTEM}"
ASSET_NAME=""
EXPECTED_SHA="$(lookup_checksum "$SUMS_FILE" "$VERSIONED_ASSET" || true)"
if [ -n "$EXPECTED_SHA" ]; then
	ASSET_NAME="$VERSIONED_ASSET"
else
	EXPECTED_SHA="$(lookup_checksum "$SUMS_FILE" "$LEGACY_ASSET" || true)"
	if [ -n "$EXPECTED_SHA" ]; then
		ASSET_NAME="$LEGACY_ASSET"
	fi
fi

if [ -z "$ASSET_NAME" ]; then
	die "release $TARGET_VERSION has no checksum entry for $VERSIONED_ASSET or $LEGACY_ASSET in blueprint.sha256"
fi

ASSET_URL="${RELEASES_URL%/}/download/$TARGET_VERSION/$ASSET_NAME"
STAGED_BIN="$TMP_DIR/$ASSET_NAME"
printf 'Downloading %s...\n' "$ASSET_NAME"
curl_fetch "$ASSET_URL" "$STAGED_BIN" || die "could not download $ASSET_URL"

ACTUAL_SHA="$(sha256_file "$STAGED_BIN")"
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
	die "SHA-256 mismatch for $ASSET_NAME: expected $EXPECTED_SHA, got $ACTUAL_SHA (active version left unchanged)"
fi
printf 'Verified SHA-256 (%s)\n' "$ACTUAL_SHA"

VERSION_DIR="$INSTALL_DIR/versions/$TARGET_VERSION"
mkdir -p "$VERSION_DIR"
chmod 755 "$STAGED_BIN"
mv -f "$STAGED_BIN" "$VERSION_DIR/blueprint"

activate_version "$TARGET_VERSION"
persist_installer "$TARGET_VERSION"
print_path_hint
printf 'Switch installed versions offline with: blueprint-install --use <version>\n'
