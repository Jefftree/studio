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

# Install ax-studio on Linux or macOS (amd64 / arm64).
#   curl -fsSL https://raw.githubusercontent.com/agentexecutor/studio/main/install.sh | AX_STUDIO_VERSION=v0.4.0-rc.1 sh

set -eu

case "$(uname -s)" in
    Darwin) OS="darwin" ;;
    Linux)  OS="linux" ;;
    *)      echo "Error: unsupported OS '$(uname -s)' (expected Darwin or Linux)." >&2; exit 1 ;;
esac

case "$(uname -m)" in
    x86_64|amd64)  ARCH="amd64" ;;
    arm64|aarch64) ARCH="arm64" ;;
    *)             echo "Error: unsupported architecture '$(uname -m)' (expected amd64 or arm64)." >&2; exit 1 ;;
esac

REPO="${AX_STUDIO_GITHUB_REPO:-agentexecutor/studio}"
INSTALL_DIR="${AX_INSTALL_DIR:-${AX_BIN_DIR:-${AX_HOME:-$HOME/.ax}/bin}}"
if [ -n "${AX_STUDIO_BASE_URL:-}" ]; then
    BASE="${AX_STUDIO_BASE_URL%/}"
elif [ -n "${AX_STUDIO_VERSION:-}" ]; then
    BASE="https://github.com/${REPO}/releases/download/${AX_STUDIO_VERSION}"
else
    BASE="https://github.com/${REPO}/releases/latest/download"
fi

ASSET="ax-studio_${OS}_${ARCH}.tar.gz"
DEST="${INSTALL_DIR}/ax-studio"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ax-studio.XXXXXX")"
trap 'rm -rf "$TMP" "${DEST}.tmp.$$"' EXIT INT TERM

echo "==> Downloading ${ASSET} from ${BASE}..."
if ! curl -fsSL "${BASE}/${ASSET}" -o "${TMP}/${ASSET}"; then
    if [ -z "${AX_STUDIO_VERSION:-}" ] && [ -z "${AX_STUDIO_BASE_URL:-}" ]; then
        echo "Hint: if no stable release is published yet, set AX_STUDIO_VERSION (e.g. AX_STUDIO_VERSION=v0.4.0-rc.1)." >&2
    fi
    exit 1
fi
curl -fsSL "${BASE}/checksums.txt" -o "${TMP}/checksums.txt"

EXPECTED="$(awk -v t="$ASSET" '$2 == t || $2 == "*" t { print $1; exit }' "${TMP}/checksums.txt")"
if [ -z "$EXPECTED" ]; then
    echo "Error: ${ASSET} missing from checksums.txt." >&2
    exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL="$(sha256sum "${TMP}/${ASSET}" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
    ACTUAL="$(shasum -a 256 "${TMP}/${ASSET}" | awk '{print $1}')"
else
    echo "Error: sha256sum or shasum is required to verify downloads." >&2
    exit 1
fi
if [ "$EXPECTED" != "$ACTUAL" ]; then
    echo "Error: SHA-256 mismatch for ${ASSET} (expected ${EXPECTED}, got ${ACTUAL})." >&2
    exit 1
fi

tar -xzf "${TMP}/${ASSET}" -C "$TMP"
mkdir -p "$INSTALL_DIR"
cp "${TMP}/ax-studio" "${DEST}.tmp.$$"
chmod 0755 "${DEST}.tmp.$$"
mv -f "${DEST}.tmp.$$" "$DEST"
if [ "$OS" = "darwin" ] && command -v xattr >/dev/null 2>&1; then
    xattr -d com.apple.quarantine "$DEST" 2>/dev/null || true
fi

echo "==> Installed $("$DEST" --version 2>/dev/null || echo ax-studio) at ${DEST}"
case ":${PATH}:" in
    *":${INSTALL_DIR}:"*) ;;
    *) printf '\nAdd %s to your PATH:\n  export PATH="%s:$PATH"\n' "$INSTALL_DIR" "$INSTALL_DIR" ;;
esac
