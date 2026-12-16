// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

func buildTestTarGz(t *testing.T, name, content string) ([]byte, string) {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	hdr := &tar.Header{
		Name: name,
		Mode: 0o755,
		Size: int64(len(content)),
	}
	if err := tw.WriteHeader(hdr); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write([]byte(content)); err != nil {
		t.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	raw := buf.Bytes()
	sum := sha256.Sum256(raw)
	return raw, hex.EncodeToString(sum[:])
}

func cleanInstallEnv(overrides ...string) []string {
	drop := map[string]bool{
		"AX_INSTALL_DIR":          true,
		"AX_HOME":                 true,
		"STUDIO_GITHUB_REPO":      true,
		"STUDIO_VERSION":          true,
		"STUDIO_RELEASE_BASE_URL": true,
		"AX_GITHUB_REPO":          true,
		"AX_VERSION":              true,
		"AX_RELEASE_BASE_URL":     true,
		"STUDIO_SKIP_AX":          true,
		"__INSTALL_SH_SOURCED":    true,
	}
	var env []string
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		if !drop[k] {
			env = append(env, kv)
		}
	}
	return append(env, overrides...)
}

func requireInstallTools(t *testing.T) string {
	t.Helper()
	for _, tool := range []string{"sh", "curl", "tar"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not available in PATH", tool)
		}
	}
	installScript, err := filepath.Abs(filepath.Join("..", "..", "install.sh"))
	if err != nil {
		t.Fatal(err)
	}
	return installScript
}

func TestInstallShAXVersionMatchesGoMod(t *testing.T) {
	goModBytes, err := os.ReadFile(filepath.Join("..", "..", "go.mod"))
	if err != nil {
		t.Fatalf("read go.mod: %v", err)
	}
	modRe := regexp.MustCompile(`(?m)^\s*github\.com/google/ax\s+(v\S+)`)
	modMatch := modRe.FindSubmatch(goModBytes)
	if len(modMatch) < 2 {
		t.Fatal("github.com/google/ax version not found in go.mod")
	}
	wantVersion := string(modMatch[1])

	scriptBytes, err := os.ReadFile(filepath.Join("..", "..", "install.sh"))
	if err != nil {
		t.Fatalf("read install.sh: %v", err)
	}
	shRe := regexp.MustCompile(`(?m)^AX_VERSION="\$\{AX_VERSION:-([^}]+)\}"$`)
	shMatch := shRe.FindSubmatch(scriptBytes)
	if len(shMatch) < 2 {
		t.Fatal("default AX_VERSION assignment not found in install.sh")
	}
	gotVersion := string(shMatch[1])

	if gotVersion != wantVersion {
		t.Errorf("install.sh default AX_VERSION = %q, want %q from go.mod", gotVersion, wantVersion)
	}
}

func TestInstallShSyntaxAndSourceGuard(t *testing.T) {
	installScript := requireInstallTools(t)

	for _, shell := range []string{"sh", "dash"} {
		if _, err := exec.LookPath(shell); err != nil {
			continue
		}
		out, err := exec.Command(shell, "-n", installScript).CombinedOutput()
		if err != nil {
			t.Errorf("%s -n install.sh failed: %v\n%s", shell, err, out)
		}
	}

	cmd := exec.Command("sh", "-c", `__INSTALL_SH_SOURCED=1 . "$1"`, "_", installScript)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("sourcing install.sh with __INSTALL_SH_SOURCED=1 failed: %v\n%s", err, out)
	}
}

func TestInstallShFreshInstallVersionPaths(t *testing.T) {
	installScript := requireInstallTools(t)
	realCurl, err := exec.LookPath("curl")
	if err != nil {
		t.Fatal(err)
	}

	studioAsset := fmt.Sprintf("ax-studio_%s_%s.tar.gz", runtime.GOOS, runtime.GOARCH)
	axAsset := fmt.Sprintf("ax_%s_%s.tar.gz", runtime.GOOS, runtime.GOARCH)

	studioLatestTar, studioLatestSHA := buildTestTarGz(t, "ax-studio", "#!/bin/sh\necho 'ax-studio v0.4.0'\n")
	studioRCTar, studioRCSHA := buildTestTarGz(t, "ax-studio", "#!/bin/sh\necho 'ax-studio v0.4.0-rc.1'\n")
	axTar, axSHA := buildTestTarGz(t, "ax", "#!/bin/sh\necho 'ax version v0.4.0 (API v1alpha1)'\n")

	var mu sync.Mutex
	var seenPaths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenPaths = append(seenPaths, r.URL.Path)
		mu.Unlock()
		switch r.URL.Path {
		case "/agentexecutor/studio/releases/latest/download/" + studioAsset:
			_, _ = w.Write(studioLatestTar)
		case "/agentexecutor/studio/releases/latest/download/checksums.txt":
			_, _ = fmt.Fprintf(w, "%s  %s\n", studioLatestSHA, studioAsset)
		case "/agentexecutor/studio/releases/download/v0.4.0-rc.1/" + studioAsset:
			_, _ = w.Write(studioRCTar)
		case "/agentexecutor/studio/releases/download/v0.4.0-rc.1/checksums.txt":
			_, _ = fmt.Fprintf(w, "%s  %s\n", studioRCSHA, studioAsset)
		case "/google/ax/releases/download/v0.4.0/" + axAsset:
			_, _ = w.Write(axTar)
		case "/google/ax/releases/download/v0.4.0/checksums.txt":
			_, _ = fmt.Fprintf(w, "%s  %s\n", axSHA, axAsset)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	shimDir := filepath.Join(t.TempDir(), "shim")
	if err := os.MkdirAll(shimDir, 0o755); err != nil {
		t.Fatal(err)
	}
	rewriteCurl := fmt.Sprintf(`#!/bin/sh
for a in "$@"; do
  set -- "$@" "$(printf '%%s' "$a" | sed 's|https://github.com|%s|g')"
  shift
done
exec '%s' "$@"
`, srv.URL, realCurl)
	if err := os.WriteFile(filepath.Join(shimDir, "curl"), []byte(rewriteCurl), 0o755); err != nil {
		t.Fatal(err)
	}

	t.Run("latest studio and pinned ax", func(t *testing.T) {
		installDir := filepath.Join(t.TempDir(), "bin")
		cmd := exec.Command("sh", installScript)
		cmd.Env = cleanInstallEnv(
			"AX_INSTALL_DIR="+installDir,
			"PATH="+shimDir+string(os.PathListSeparator)+os.Getenv("PATH"),
		)
		outBytes, err := cmd.CombinedOutput()
		out := string(outBytes)
		if err != nil {
			t.Fatalf("install.sh failed: %v\n%s", err, out)
		}

		studioOut, err := exec.Command(filepath.Join(installDir, "ax-studio"), "--version").CombinedOutput()
		if err != nil || strings.TrimSpace(string(studioOut)) != "ax-studio v0.4.0" {
			t.Fatalf("ax-studio --version = %q, err=%v", studioOut, err)
		}
		axOut, err := exec.Command(filepath.Join(installDir, "ax"), "version").CombinedOutput()
		if err != nil || strings.TrimSpace(string(axOut)) != "ax version v0.4.0 (API v1alpha1)" {
			t.Fatalf("ax version = %q, err=%v", axOut, err)
		}
		for _, want := range []string{
			"Installed ax-studio v0.4.0",
			"Installed ax version v0.4.0 (API v1alpha1)",
			"export PATH=",
		} {
			if !strings.Contains(out, want) {
				t.Errorf("output missing %q:\n%s", want, out)
			}
		}
	})

	t.Run("explicit STUDIO_VERSION and AX_VERSION", func(t *testing.T) {
		mu.Lock()
		seenPaths = nil
		mu.Unlock()

		installDir := filepath.Join(t.TempDir(), "bin")
		cmd := exec.Command("sh", installScript)
		cmd.Env = cleanInstallEnv(
			"AX_INSTALL_DIR="+installDir,
			"STUDIO_VERSION=v0.4.0-rc.1",
			"AX_VERSION=v0.4.0",
			"PATH="+shimDir+string(os.PathListSeparator)+os.Getenv("PATH"),
		)
		outBytes, err := cmd.CombinedOutput()
		out := string(outBytes)
		if err != nil {
			t.Fatalf("install.sh failed: %v\n%s", err, out)
		}

		studioOut, err := exec.Command(filepath.Join(installDir, "ax-studio"), "--version").CombinedOutput()
		if err != nil || strings.TrimSpace(string(studioOut)) != "ax-studio v0.4.0-rc.1" {
			t.Fatalf("ax-studio --version = %q, err=%v", studioOut, err)
		}
		mu.Lock()
		gotPaths := strings.Join(seenPaths, "\n")
		mu.Unlock()
		for _, want := range []string{
			"/agentexecutor/studio/releases/download/v0.4.0-rc.1/" + studioAsset,
			"/google/ax/releases/download/v0.4.0/" + axAsset,
		} {
			if !strings.Contains(gotPaths, want) {
				t.Errorf("expected request to %q, got:\n%s", want, gotPaths)
			}
		}
	})
}

func TestInstallShBehaviors(t *testing.T) {
	installScript := requireInstallTools(t)
	studioAsset := fmt.Sprintf("ax-studio_%s_%s.tar.gz", runtime.GOOS, runtime.GOARCH)
	axAsset := fmt.Sprintf("ax_%s_%s.tar.gz", runtime.GOOS, runtime.GOARCH)

	type serveState struct {
		mu             sync.RWMutex
		studioTar      []byte
		studioChecksum string
		axTar          []byte
		axChecksum     string
		studioReqs     atomic.Int32
		axReqs         atomic.Int32
	}

	newServer := func(t *testing.T, studioVer, axVer string) (*httptest.Server, *serveState) {
		t.Helper()
		sTar, sSHA := buildTestTarGz(t, "ax-studio", fmt.Sprintf("#!/bin/sh\necho 'ax-studio %s'\n", studioVer))
		aTar, aSHA := buildTestTarGz(t, "ax", fmt.Sprintf("#!/bin/sh\necho 'ax version %s (API v1alpha1)'\n", axVer))
		st := &serveState{
			studioTar:      sTar,
			studioChecksum: sSHA,
			axTar:          aTar,
			axChecksum:     aSHA,
		}
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			st.mu.RLock()
			defer st.mu.RUnlock()
			switch r.URL.Path {
			case "/studio/" + studioAsset:
				st.studioReqs.Add(1)
				_, _ = w.Write(st.studioTar)
			case "/studio/checksums.txt":
				st.studioReqs.Add(1)
				_, _ = fmt.Fprintf(w, "%s  %s\n", st.studioChecksum, studioAsset)
			case "/ax/" + axAsset:
				st.axReqs.Add(1)
				_, _ = w.Write(st.axTar)
			case "/ax/checksums.txt":
				st.axReqs.Add(1)
				_, _ = fmt.Fprintf(w, "%s  %s\n", st.axChecksum, axAsset)
			default:
				http.NotFound(w, r)
			}
		}))
		t.Cleanup(srv.Close)
		return srv, st
	}

	t.Run("re-run skips matching ax while updating ax-studio", func(t *testing.T) {
		srv, st := newServer(t, "v0.4.0", "v0.4.0")
		installDir := filepath.Join(t.TempDir(), "bin")

		run := func() string {
			cmd := exec.Command("sh", installScript)
			cmd.Env = cleanInstallEnv(
				"AX_INSTALL_DIR="+installDir,
				"STUDIO_RELEASE_BASE_URL="+srv.URL+"/studio",
				"AX_RELEASE_BASE_URL="+srv.URL+"/ax",
				"AX_VERSION=v0.4.0",
			)
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("install.sh failed: %v\n%s", err, out)
			}
			return string(out)
		}

		run()
		if st.axReqs.Load() == 0 {
			t.Fatal("expected initial run to download ax")
		}

		// Publish newer Studio and verify re-run skips ax completely.
		newTar, newSHA := buildTestTarGz(t, "ax-studio", "#!/bin/sh\necho 'ax-studio v0.4.1'\n")
		st.mu.Lock()
		st.studioTar = newTar
		st.studioChecksum = newSHA
		st.mu.Unlock()
		st.studioReqs.Store(0)
		st.axReqs.Store(0)

		out := run()
		if got := st.axReqs.Load(); got != 0 {
			t.Errorf("expected 0 ax HTTP requests on matching re-run, got %d", got)
		}
		if st.studioReqs.Load() == 0 {
			t.Error("expected ax-studio to be re-downloaded on re-run")
		}
		if !strings.Contains(out, "Keeping existing ax version v0.4.0 (API v1alpha1)") {
			t.Errorf("expected output to report keeping existing ax, got:\n%s", out)
		}
		studioOut, err := exec.Command(filepath.Join(installDir, "ax-studio"), "--version").CombinedOutput()
		if err != nil || strings.TrimSpace(string(studioOut)) != "ax-studio v0.4.1" {
			t.Fatalf("ax-studio --version = %q, err=%v", studioOut, err)
		}
	})

	t.Run("upgrades older rc ax binary", func(t *testing.T) {
		srv, st := newServer(t, "v0.4.0", "v0.4.0")
		installDir := filepath.Join(t.TempDir(), "bin")
		if err := os.MkdirAll(installDir, 0o755); err != nil {
			t.Fatal(err)
		}
		oldAX := filepath.Join(installDir, "ax")
		if err := os.WriteFile(oldAX, []byte("#!/bin/sh\necho 'ax version v0.4.0-rc.2 (API v1alpha1)'\n"), 0o755); err != nil {
			t.Fatal(err)
		}

		cmd := exec.Command("sh", installScript)
		cmd.Env = cleanInstallEnv(
			"AX_INSTALL_DIR="+installDir,
			"STUDIO_RELEASE_BASE_URL="+srv.URL+"/studio",
			"AX_RELEASE_BASE_URL="+srv.URL+"/ax",
			"AX_VERSION=v0.4.0",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("install.sh failed: %v\n%s", err, out)
		}

		if st.axReqs.Load() == 0 {
			t.Fatal("expected installer to download ax v0.4.0 to replace v0.4.0-rc.2")
		}
		axOut, err := exec.Command(oldAX, "version").CombinedOutput()
		if err != nil || strings.TrimSpace(string(axOut)) != "ax version v0.4.0 (API v1alpha1)" {
			t.Fatalf("upgraded ax version = %q, err=%v", axOut, err)
		}
	})

	t.Run("STUDIO_SKIP_AX skips ax download", func(t *testing.T) {
		srv, st := newServer(t, "v0.4.0", "v0.4.0")
		installDir := filepath.Join(t.TempDir(), "bin")

		cmd := exec.Command("sh", installScript)
		cmd.Env = cleanInstallEnv(
			"AX_INSTALL_DIR="+installDir,
			"STUDIO_RELEASE_BASE_URL="+srv.URL+"/studio",
			"AX_RELEASE_BASE_URL="+srv.URL+"/ax",
			"STUDIO_SKIP_AX=1",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("install.sh failed: %v\n%s", err, out)
		}

		if got := st.axReqs.Load(); got != 0 {
			t.Errorf("expected 0 ax HTTP requests with STUDIO_SKIP_AX=1, got %d", got)
		}
		if _, err := os.Stat(filepath.Join(installDir, "ax")); !os.IsNotExist(err) {
			t.Errorf("expected ax not to be installed, stat err=%v", err)
		}
		if _, err := os.Stat(filepath.Join(installDir, "ax-studio")); err != nil {
			t.Errorf("expected ax-studio to be installed: %v", err)
		}
	})

	t.Run("checksum mismatch aborts without installing corrupted binary", func(t *testing.T) {
		for _, tc := range []struct {
			name     string
			badField string
		}{
			{name: "studio archive", badField: "studio"},
			{name: "ax archive", badField: "ax"},
		} {
			t.Run(tc.name, func(t *testing.T) {
				srv, st := newServer(t, "v0.4.0", "v0.4.0")
				st.mu.Lock()
				if tc.badField == "studio" {
					st.studioChecksum = strings.Repeat("0", 64)
				} else {
					st.axChecksum = strings.Repeat("0", 64)
				}
				st.mu.Unlock()

				installDir := filepath.Join(t.TempDir(), "bin")
				cmd := exec.Command("sh", installScript)
				cmd.Env = cleanInstallEnv(
					"AX_INSTALL_DIR="+installDir,
					"STUDIO_RELEASE_BASE_URL="+srv.URL+"/studio",
					"AX_RELEASE_BASE_URL="+srv.URL+"/ax",
					"AX_VERSION=v0.4.0",
				)
				outBytes, err := cmd.CombinedOutput()
				if err == nil {
					t.Fatalf("expected checksum mismatch to fail, output:\n%s", outBytes)
				}
				if !strings.Contains(string(outBytes), "SHA-256 mismatch") {
					t.Errorf("expected SHA-256 mismatch error, got:\n%s", outBytes)
				}
				entries, err := os.ReadDir(installDir)
				if err != nil {
					t.Fatal(err)
				}
				if len(entries) != 0 {
					t.Errorf("expected empty install dir after failed checksum, found %d entries", len(entries))
				}
			})
		}
	})

	t.Run("warns when earlier PATH entry shadows installed binary", func(t *testing.T) {
		srv, _ := newServer(t, "v0.4.0", "v0.4.0")
		tmp := t.TempDir()
		installDir := filepath.Join(tmp, "ax-bin")
		shadowDir := filepath.Join(tmp, "shadow-bin")
		if err := os.MkdirAll(shadowDir, 0o755); err != nil {
			t.Fatal(err)
		}
		for _, bin := range []string{"ax-studio", "ax"} {
			if err := os.WriteFile(filepath.Join(shadowDir, bin), []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
				t.Fatal(err)
			}
		}

		cmd := exec.Command("sh", installScript)
		cmd.Env = cleanInstallEnv(
			"AX_INSTALL_DIR="+installDir,
			"STUDIO_RELEASE_BASE_URL="+srv.URL+"/studio",
			"AX_RELEASE_BASE_URL="+srv.URL+"/ax",
			"AX_VERSION=v0.4.0",
			"PATH="+shadowDir+string(os.PathListSeparator)+installDir+string(os.PathListSeparator)+os.Getenv("PATH"),
		)
		outBytes, err := cmd.CombinedOutput()
		out := string(outBytes)
		if err != nil {
			t.Fatalf("install.sh failed: %v\n%s", err, out)
		}
		for _, want := range []string{
			"Warning: 'ax-studio' on your PATH resolves to " + filepath.Join(shadowDir, "ax-studio"),
			"Warning: 'ax' on your PATH resolves to " + filepath.Join(shadowDir, "ax"),
		} {
			if !strings.Contains(out, want) {
				t.Errorf("expected shadowing warning %q in output:\n%s", want, out)
			}
		}
	})
}
