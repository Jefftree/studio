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

package studio

import (
	"os"
	"strings"
)

// The images `ax local start` deploys when you don't choose others.
//
// Studio pins official AX images built from the same AX release as its go.mod
// (v0.4.0) for one-click local setup, including when `ax` was built from source
// without release defaults. Each is multi-arch (amd64 and arm64) and pinned by
// digest.
const (
	// DefaultServerImage is the ax-server image (--server-image).
	DefaultServerImage = "ghcr.io/google/ax/ax-server@sha256:9f40596dac13bcaea1266d468070093a40ebddaff5086771fca9732ede6f7e31"
	// DefaultRunnerVolumeImage is the runner volume (--runner-volume-image):
	// AX's task runner, mounted into every task at /usr/local/bin/ax-runner.
	// Agent images such as agentexecutor/images' agy-cli don't ship a runner
	// of their own, so without it their tasks can't start.
	DefaultRunnerVolumeImage = "ghcr.io/google/ax/ax-runner-volume@sha256:b9c3410f6a99bbf436b49af0912c84b00671c91f97a31d7356efc635343ed3ff"
)

// SetupImages are the images setup uses unless you choose others, and where
// each comes from: "env" when AX_SERVER_IMAGE or AX_RUNNER_VOLUME_IMAGE sets it
// for Studio, "studio" for Studio's pinned default. AX no longer has a default
// task image (rc.2 dropped --default-task-image): every task names its own.
type SetupImages struct {
	ServerImage              string `json:"serverImage"`
	ServerImageFrom          string `json:"serverImageFrom"`
	RunnerVolumeImage        string `json:"runnerVolumeImage"`
	RunnerVolumeImageFrom    string `json:"runnerVolumeImageFrom"`
	RunnerVolumeImageAllowed bool   `json:"runnerVolumeImageAllowed"`
}

// setupImages says which images `ax local start` gets when the request names
// none. An image set in Studio's environment wins over Studio's default.
func setupImages(flags AXFlags) SetupImages {
	out := SetupImages{
		ServerImage: DefaultServerImage, ServerImageFrom: "studio",
		RunnerVolumeImage: DefaultRunnerVolumeImage, RunnerVolumeImageFrom: "studio", RunnerVolumeImageAllowed: flags.RunnerVolumeImage,
	}
	if v := strings.TrimSpace(os.Getenv("AX_SERVER_IMAGE")); v != "" {
		out.ServerImage, out.ServerImageFrom = v, "env"
	}
	if v := strings.TrimSpace(os.Getenv("AX_RUNNER_VOLUME_IMAGE")); v != "" {
		out.RunnerVolumeImage, out.RunnerVolumeImageFrom = v, "env"
	}
	return out
}
