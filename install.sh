#!/usr/bin/env sh
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# AX Studio one-line installer for macOS and Linux.
#
# Installs ax-studio and the matching ax CLI into ~/.ax/bin.
#
# Usage:
#   curl -fsSL https://github.com/agentexecutor/studio/releases/latest/download/install.sh | sh
#
# Environment overrides:
#   AX_INSTALL_DIR          Target directory for ax-studio and ax (default: ~/.ax/bin)
#   STUDIO_GITHUB_REPO      GitHub org/repo for AX Studio releases (default: agentexecutor/studio)
#   STUDIO_VERSION          AX Studio release tag (e.g. v0.4.0); empty uses latest stable release
#   STUDIO_RELEASE_BASE_URL Explicit base URL hosting ax-studio_<os>_<arch>.tar.gz and checksums.txt
#   AX_GITHUB_REPO          GitHub org/repo for AX CLI releases (default: google/ax)
#   AX_VERSION              AX CLI release tag to install alongside Studio (default: v0.4.0)
#   AX_RELEASE_BASE_URL     Explicit base URL hosting ax_<os>_<arch>.tar.gz and checksums.txt
#   STUDIO_SKIP_AX          Set to 1 to install ax-studio only and skip installing ax

set -eu

STUDIO_GITHUB_REPO="${STUDIO_GITHUB_REPO:-agentexecutor/studio}"
STUDIO_VERSION="${STUDIO_VERSION:-}"
STUDIO_RELEASE_BASE_URL="${STUDIO_RELEASE_BASE_URL:-}"
AX_GITHUB_REPO="${AX_GITHUB_REPO:-google/ax}"
AX_VERSION="${AX_VERSION:-v0.4.0}"
AX_RELEASE_BASE_URL="${AX_RELEASE_BASE_URL:-}"
STUDIO_SKIP_AX="${STUDIO_SKIP_AX:-0}"

detect_os() {
    _kernel="$(uname -s)"
    case "$_kernel" in
        Darwin) OS="darwin" ;;
        Linux)  OS="linux" ;;
        *)
            echo "Error: unsupported operating system '$_kernel'. AX Studio supports macOS (Darwin) and Linux." >&2
            return 1
            ;;
    esac
}

detect_arch() {
    _machine="$(uname -m)"
    case "$_machine" in
        x86_64|amd64)   ARCH="amd64" ;;
        arm64|aarch64)  ARCH="arm64" ;;
        *)
            echo "Error: unsupported CPU architecture '$_machine'. AX Studio supports amd64 (x86_64) and arm64." >&2
            return 1
            ;;
    esac
}

preflight_os() {
    if [ "$OS" = "darwin" ]; then
        if command -v sw_vers >/dev/null 2>&1; then
            _macos_ver="$(sw_vers -productVersion)"
            _macos_major="$(printf '%s' "$_macos_ver" | cut -d. -f1)"
            if [ "${_macos_major:-0}" -lt 13 ]; then
                echo "Error: AX Studio on macOS requires macOS 13 (Ventura) or later (detected $_macos_ver)." >&2
                return 1
            fi
        fi
    fi
}

sha256_file() {
    _file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$_file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$_file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$_file" | awk '{print $NF}'
    else
        echo "Error: sha256sum, shasum, or openssl is required to verify downloads." >&2
        return 1
    fi
}

resolve_install_dir() {
    if [ -n "${AX_INSTALL_DIR:-}" ]; then
        INSTALL_DIR="$AX_INSTALL_DIR"
    elif [ -n "${AX_HOME:-}" ]; then
        INSTALL_DIR="${AX_HOME}/bin"
    else
        INSTALL_DIR="${HOME}/.ax/bin"
    fi
    if [ "$INSTALL_DIR" != "/" ]; then
        INSTALL_DIR="${INSTALL_DIR%/}"
    fi
    mkdir -p "$INSTALL_DIR"
}

verify_checksum() {
    _archive="$1"
    _archive_name="$2"
    _checksums_file="$3"

    _expected="$(awk -v target="$_archive_name" '$2 == target || $2 == "*" target { print $1; exit }' "$_checksums_file")"
    if [ -z "$_expected" ]; then
        echo "Error: checksum entry for '$_archive_name' not found in checksums.txt." >&2
        return 1
    fi
    _actual="$(sha256_file "$_archive")"
    if [ "$_expected" != "$_actual" ]; then
        echo "Error: SHA-256 mismatch for $_archive_name (expected $_expected, got $_actual)." >&2
        return 1
    fi
}

installed_ax_version() {
    _bin="$1"
    [ -x "$_bin" ] || return 1
    _out="$("$_bin" version 2>/dev/null)" || return 1
    # `ax version` prints: "ax version v0.4.0 (API v1alpha1)"
    printf '%s\n' "$_out" | awk 'tolower($1) == "ax" && tolower($2) == "version" { print $3; exit }'
}

install_binary() {
    _src="$1"
    _dst="$2"
    _stage="${_dst}.tmp.$$"
    if ! cp "$_src" "$_stage" || ! chmod 0755 "$_stage"; then
        rm -f "$_stage"
        return 1
    fi
    if [ "$OS" = "darwin" ] && command -v xattr >/dev/null 2>&1; then
        xattr -d com.apple.quarantine "$_stage" >/dev/null 2>&1 || true
    fi
    if ! mv -f "$_stage" "$_dst"; then
        rm -f "$_stage"
        return 1
    fi
}

warn_if_shadowed() {
    _name="$1"
    _installed="$2"
    _found="$(command -v "$_name" 2>/dev/null || true)"
    case "$_found" in
        /*) ;;
        *) return 0 ;;
    esac
    _found_dir="$(cd "$(dirname "$_found")" 2>/dev/null && pwd -P || dirname "$_found")"
    _inst_dir="$(cd "$(dirname "$_installed")" 2>/dev/null && pwd -P || dirname "$_installed")"
    if [ "$_found_dir" != "$_inst_dir" ] || [ "$(basename "$_found")" != "$(basename "$_installed")" ]; then
        echo "Warning: '${_name}' on your PATH resolves to ${_found}, shadowing ${_installed}."
        _warned=1
    fi
}

install_main() {
    detect_os
    detect_arch
    preflight_os
    resolve_install_dir

    if ! command -v curl >/dev/null 2>&1; then
        echo "Error: curl is required to download AX Studio." >&2
        return 1
    fi
    if ! command -v tar >/dev/null 2>&1; then
        echo "Error: tar is required to extract AX Studio." >&2
        return 1
    fi

    _studio_dest="${INSTALL_DIR}/ax-studio"
    _ax_dest="${INSTALL_DIR}/ax"

    if [ -n "$STUDIO_RELEASE_BASE_URL" ]; then
        _studio_base="${STUDIO_RELEASE_BASE_URL%/}"
    elif [ -n "$STUDIO_VERSION" ]; then
        _studio_base="https://github.com/${STUDIO_GITHUB_REPO}/releases/download/${STUDIO_VERSION}"
    else
        _studio_base="https://github.com/${STUDIO_GITHUB_REPO}/releases/latest/download"
    fi

    _need_ax=1
    if [ "$STUDIO_SKIP_AX" = "1" ]; then
        _need_ax=0
    elif [ -n "$AX_VERSION" ] && [ -x "$_ax_dest" ]; then
        _existing_ax_ver="$(installed_ax_version "$_ax_dest" || true)"
        if [ "$_existing_ax_ver" = "$AX_VERSION" ]; then
            _need_ax=0
        fi
    fi

    if [ "$_need_ax" -eq 1 ]; then
        if [ -n "$AX_RELEASE_BASE_URL" ]; then
            _ax_base="${AX_RELEASE_BASE_URL%/}"
        elif [ -n "$AX_VERSION" ]; then
            _ax_base="https://github.com/${AX_GITHUB_REPO}/releases/download/${AX_VERSION}"
        else
            _ax_base="https://github.com/${AX_GITHUB_REPO}/releases/latest/download"
        fi
    fi

    _studio_asset="ax-studio_${OS}_${ARCH}.tar.gz"
    _ax_asset="ax_${OS}_${ARCH}.tar.gz"

    _tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/ax-studio-install.XXXXXX")"
    trap 'rm -rf "$_tmpdir"' EXIT
    trap 'rm -rf "$_tmpdir"; exit 130' INT
    trap 'rm -rf "$_tmpdir"; exit 143' TERM

    echo "==> Downloading AX Studio (${OS}/${ARCH}) from ${_studio_base}/${_studio_asset}..."
    curl -fsSL "${_studio_base}/${_studio_asset}" -o "${_tmpdir}/${_studio_asset}" &
    _pid_studio_bin=$!
    curl -fsSL "${_studio_base}/checksums.txt" -o "${_tmpdir}/studio_checksums.txt" &
    _pid_studio_sum=$!

    if [ "$_need_ax" -eq 1 ]; then
        echo "==> Downloading AX (${OS}/${ARCH}) from ${_ax_base}/${_ax_asset}..."
        curl -fsSL "${_ax_base}/${_ax_asset}" -o "${_tmpdir}/${_ax_asset}" &
        _pid_ax_bin=$!
        curl -fsSL "${_ax_base}/checksums.txt" -o "${_tmpdir}/ax_checksums.txt" &
        _pid_ax_sum=$!
    fi

    _dl_failed=0
    if ! wait "$_pid_studio_bin"; then
        echo "Error: failed to download ${_studio_base}/${_studio_asset}." >&2
        _dl_failed=1
    fi
    if ! wait "$_pid_studio_sum"; then
        echo "Error: failed to download ${_studio_base}/checksums.txt." >&2
        _dl_failed=1
    fi
    if [ "$_need_ax" -eq 1 ]; then
        if ! wait "$_pid_ax_bin"; then
            echo "Error: failed to download ${_ax_base}/${_ax_asset}." >&2
            _dl_failed=1
        fi
        if ! wait "$_pid_ax_sum"; then
            echo "Error: failed to download ${_ax_base}/checksums.txt." >&2
            _dl_failed=1
        fi
    fi
    if [ "$_dl_failed" -ne 0 ]; then
        return 1
    fi

    if [ "$_need_ax" -eq 1 ]; then
        echo "==> Verifying SHA-256 checksums..."
    else
        echo "==> Verifying SHA-256 checksum..."
    fi
    verify_checksum "${_tmpdir}/${_studio_asset}" "$_studio_asset" "${_tmpdir}/studio_checksums.txt"
    if [ "$_need_ax" -eq 1 ]; then
        verify_checksum "${_tmpdir}/${_ax_asset}" "$_ax_asset" "${_tmpdir}/ax_checksums.txt"
    fi

    mkdir -p "${_tmpdir}/studio"
    tar -xzf "${_tmpdir}/${_studio_asset}" -C "${_tmpdir}/studio"
    if [ ! -f "${_tmpdir}/studio/ax-studio" ]; then
        echo "Error: archive ${_studio_asset} did not contain an 'ax-studio' binary." >&2
        return 1
    fi

    if [ "$_need_ax" -eq 1 ]; then
        mkdir -p "${_tmpdir}/ax"
        tar -xzf "${_tmpdir}/${_ax_asset}" -C "${_tmpdir}/ax"
        if [ ! -f "${_tmpdir}/ax/ax" ]; then
            echo "Error: archive ${_ax_asset} did not contain an 'ax' binary." >&2
            return 1
        fi
    fi

    install_binary "${_tmpdir}/studio/ax-studio" "$_studio_dest"
    if [ "$_need_ax" -eq 1 ]; then
        install_binary "${_tmpdir}/ax/ax" "$_ax_dest"
    fi

    _studio_ver="$("$_studio_dest" --version 2>/dev/null || echo "ax-studio installed")"
    echo "==> Installed ${_studio_ver} at ${_studio_dest}"
    if [ "$_need_ax" -eq 1 ]; then
        _ax_ver="$("$_ax_dest" version 2>/dev/null || echo "ax installed")"
        echo "==> Installed ${_ax_ver} at ${_ax_dest}"
    elif [ "$STUDIO_SKIP_AX" != "1" ] && [ -x "$_ax_dest" ]; then
        _ax_ver="$("$_ax_dest" version 2>/dev/null || echo "ax installed")"
        echo "==> Keeping existing ${_ax_ver} at ${_ax_dest}"
    fi

    case ":${PATH}:" in
        *":${INSTALL_DIR}:"*|*":${INSTALL_DIR}/:"*)
            _on_path=1
            ;;
        *)
            _on_path=0
            ;;
    esac

    echo ""
    if [ "$_on_path" -eq 0 ]; then
        echo "Add ${INSTALL_DIR} to your PATH:"
        echo "  export PATH=\"${INSTALL_DIR}:\$PATH\""
        echo ""
    fi
    _warned=0
    warn_if_shadowed "ax-studio" "$_studio_dest"
    if [ "$STUDIO_SKIP_AX" != "1" ] && [ -x "$_ax_dest" ]; then
        warn_if_shadowed "ax" "$_ax_dest"
    fi
    if [ "$_warned" -eq 1 ]; then
        echo ""
    fi
    echo "Next step: launch AX Studio:"
    if [ "$_on_path" -eq 1 ]; then
        echo "  ax-studio"
    else
        echo "  ${_studio_dest}"
    fi
}

if [ "${__INSTALL_SH_SOURCED:-0}" != "1" ]; then
    install_main "$@"
fi
