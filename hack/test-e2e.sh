#!/usr/bin/env bash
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

# End-to-end smoke test for AX Studio against a live Kind + Agent Substrate
# cluster. Exercises Studio's real UI manifest generator and HTTP/SSE API:
#   1. Blank preset lifecycle (list, logs, PTY terminal, suspend, resume)
#   2. New Git Workspace + Gateway + warm snapshot tag hit inside gVisor
#   3. Default Antigravity preset (credential secret, image pull, runner volume)
#   4. Default Antigravity preset + New Git Workspace warm snapshot hit
#
# Optional overrides for testing against locally built AX (e.g. google/ax main):
#   AX_VERSION              AX release tag to install via install.sh (default: go.mod)
#   AX_BIN                  Prebuilt ax CLI binary (skips install.sh)
#   AX_SERVER_IMAGE         Digest-pinned ax-server image passed to Studio setup
#   AX_RUNNER_VOLUME_IMAGE  Digest-pinned ax-runner-volume image passed to Studio setup
#   AX_TASK_IMAGE           Digest-pinned image overriding the Blank preset image
#   KEEP_CLUSTER            Set to "true" to leave ax-local running on exit
#   OVERWRITE_LOCAL_CLUSTER Set to "true" to reuse an existing ax-local cluster

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TMP_DIR="${REPO_ROOT}/.tmp/e2e"
HOME_DIR="${TMP_DIR}/home"
COOKIE_JAR="${TMP_DIR}/cookies.txt"
CLUSTER="ax-local"
CONTAINER_CLI="${CONTAINER_CLI:-docker}"

if "${CONTAINER_CLI}" container inspect "${CLUSTER}-control-plane" >/dev/null 2>&1 && [[ "${OVERWRITE_LOCAL_CLUSTER:-false}" != "true" ]]; then
  echo "Error: Kind container '${CLUSTER}-control-plane' already exists. Set OVERWRITE_LOCAL_CLUSTER=true to reuse it (and delete it on exit unless KEEP_CLUSTER=true)." >&2
  exit 1
fi

CUSTOM_AX_BIN="${AX_BIN:-}"
CUSTOM_SERVER_IMAGE="${AX_SERVER_IMAGE:-}"
CUSTOM_RUNNER_VOLUME_IMAGE="${AX_RUNNER_VOLUME_IMAGE:-}"
CUSTOM_TASK_IMAGE="${AX_TASK_IMAGE:-}"

chmod -R u+w "${TMP_DIR}" 2>/dev/null || true
rm -rf "${TMP_DIR}"
mkdir -p "${HOME_DIR}/.ax/bin"
GOMODCACHE="$(go env GOMODCACHE)"
GOCACHE="$(go env GOCACHE)"
export GOMODCACHE GOCACHE
export HOME="${HOME_DIR}"
export KUBECONFIG="${TMP_DIR}/kubeconfig"
unset AX_HOME AX_BIN_DIR AX_BIN AX_SERVER AX_SERVER_IMAGE AX_RUNNER_VOLUME_IMAGE

AX_VERSION="${AX_VERSION:-$(awk '$1 == "github.com/google/ax" { print $2; exit }' "${REPO_ROOT}/go.mod")}"
AX_INSTALL_URL="${AX_INSTALL_URL:-https://raw.githubusercontent.com/google/ax/${AX_VERSION}/install.sh}"
STUDIO_PID=""

log() {
  printf '\n==> %s\n' "$*" >&2
}

resolve_kubectl() {
  if command -v kubectl >/dev/null 2>&1; then
    command -v kubectl
  elif [[ -x "${HOME_DIR}/.ax/bin/kubectl" ]]; then
    printf '%s\n' "${HOME_DIR}/.ax/bin/kubectl"
  fi
}

cleanup() {
  local status=$? kctl=""
  if [[ -n "${STUDIO_PID}" ]] && kill -0 "${STUDIO_PID}" 2>/dev/null; then
    kill "${STUDIO_PID}" 2>/dev/null || true
    wait "${STUDIO_PID}" 2>/dev/null || true
  fi
  if ((status != 0)); then
    if [[ -f "${TMP_DIR}/studio.log" ]]; then
      log "E2E failed: dumping studio.log tail:"
      tail -n 120 "${TMP_DIR}/studio.log" >&2 || true
    fi
    kctl="$(resolve_kubectl || true)"
    if [[ -n "${kctl}" && -f "${KUBECONFIG}" ]]; then
      log "E2E failed: dumping cluster diagnostics:"
      "${kctl}" get pods -A -o wide >&2 || true
      "${kctl}" -n ax-system logs deployment/ax-server --tail=120 >&2 || true
    fi
  fi
  if [[ "${KEEP_CLUSTER:-false}" != "true" ]] && [[ -x "${HOME_DIR}/.ax/bin/ax" ]]; then
    "${HOME_DIR}/.ax/bin/ax" local delete --name "${CLUSTER}" >/dev/null 2>&1 || true
  fi
  exit "${status}"
}
trap cleanup EXIT

if [[ -n "${CUSTOM_AX_BIN}" ]]; then
  log "Using prebuilt ax (${CUSTOM_AX_BIN}) and building ax-studio into isolated HOME=${HOME_DIR}..."
  cp "${CUSTOM_AX_BIN}" "${HOME_DIR}/.ax/bin/ax"
  chmod 0755 "${HOME_DIR}/.ax/bin/ax"
else
  log "Installing ax (${AX_VERSION}) and building ax-studio into isolated HOME=${HOME_DIR}..."
  curl -fsSL --max-time 60 "${AX_INSTALL_URL}" | AX_VERSION="${AX_VERSION}" AX_SKIP_STUDIO=1 sh
fi
(cd "${REPO_ROOT}" && make build VERSION="e2e" BINARY="${HOME_DIR}/.ax/bin/ax-studio")

PORT="$(node -e 'const net = require("net"); const s = net.createServer(); s.listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); });')"
STUDIO_URL="http://127.0.0.1:${PORT}"

STUDIO_ENV=(
  "HOME=${HOME_DIR}"
  "KUBECONFIG=${KUBECONFIG}"
  "PATH=/usr/local/bin:/usr/bin:/bin"
)
if [[ -n "${CUSTOM_SERVER_IMAGE}" ]]; then
  STUDIO_ENV+=("AX_SERVER_IMAGE=${CUSTOM_SERVER_IMAGE}")
fi
if [[ -n "${CUSTOM_RUNNER_VOLUME_IMAGE}" ]]; then
  STUDIO_ENV+=("AX_RUNNER_VOLUME_IMAGE=${CUSTOM_RUNNER_VOLUME_IMAGE}")
fi

log "Starting ax-studio standalone at ${STUDIO_URL} (with ~/.ax/bin off PATH)..."
env -i "${STUDIO_ENV[@]}" \
  "${HOME_DIR}/.ax/bin/ax-studio" --addr "127.0.0.1:${PORT}" --no-open >"${TMP_DIR}/studio.log" 2>&1 &
STUDIO_PID=$!

for _ in $(seq 1 40); do
  curl -fsS --max-time 5 "${STUDIO_URL}/healthz" >/dev/null 2>&1 && break
  sleep 0.25
done
if ! kill -0 "${STUDIO_PID}" 2>/dev/null || ! curl -fsS --max-time 5 "${STUDIO_URL}/healthz" >/dev/null 2>&1; then
  echo "ax-studio failed to become healthy at ${STUDIO_URL}" >&2
  exit 1
fi

BOOT="$(curl -fsS --max-time 30 -c "${COOKIE_JAR}" "${STUDIO_URL}/api/bootstrap")"
CSRF="$(printf '%s' "${BOOT}" | jq -r '.csrfToken')"
BOOT_AX_BIN="$(printf '%s' "${BOOT}" | jq -r '.axBinary')"
if [[ "${BOOT_AX_BIN}" != "${HOME_DIR}/.ax/bin/ax" ]]; then
  echo "expected axBinary=${HOME_DIR}/.ax/bin/ax, got '${BOOT_AX_BIN}'" >&2
  exit 1
fi

studio_get() {
  curl -fsS --max-time 30 -b "${COOKIE_JAR}" "${STUDIO_URL}$1"
}

studio_post() {
  curl -fsS --max-time "${3:-360}" -b "${COOKIE_JAR}" \
    -H "Content-Type: application/json" \
    -H "X-AX-CSRF-Token: ${CSRF}" \
    -d "$2" "${STUDIO_URL}$1"
}

dump_check_diag() {
  local label="$1" task="${2:-}" kctl=""
  log "Diagnostics for ${label}:"
  if [[ -n "${task}" ]]; then
    studio_get "/api/tasks/get?context=${CLUSTER}&atespace=default&name=${task}" 2>/dev/null | jq '.task.status // .' >&2 || true
    studio_get "/api/tasks/logs?context=${CLUSTER}&atespace=default&name=${task}" 2>/dev/null | tail -n 60 >&2 || true
  fi
  kctl="$(resolve_kubectl || true)"
  if [[ -n "${kctl}" && -f "${KUBECONFIG}" ]]; then
    "${kctl}" get pods -A -o wide >&2 || true
    "${kctl}" -n ax-system logs deployment/ax-server --tail=80 >&2 || true
  fi
}

log "Starting local cluster '${CLUSTER}' through Studio (POST /api/env/local/up)..."
studio_post "/api/env/local/up" '{"purpose":"setup"}' 60 >/dev/null
SETUP_DEADLINE=$((SECONDS + 600))
while true; do
  ENV_JSON="$(studio_get "/api/env/status?fresh=1" || true)"
  OP_STATUS="$(printf '%s' "${ENV_JSON}" | jq -r '.operation.status // empty' 2>/dev/null || true)"
  OP_ERR="$(printf '%s' "${ENV_JSON}" | jq -r '.operation.error // empty' 2>/dev/null || true)"
  STATE="$(printf '%s' "${ENV_JSON}" | jq -r '.local.state // empty' 2>/dev/null || true)"
  ACCESS="$(printf '%s' "${ENV_JSON}" | jq -r '.local.access // empty' 2>/dev/null || true)"
  if [[ "${OP_STATUS}" == "failed" || "${OP_STATUS}" == "error" || -n "${OP_ERR}" ]]; then
    echo "Studio cluster setup failed: ${OP_ERR:-status=${OP_STATUS}}" >&2
    printf '%s\n' "${ENV_JSON}" | jq '.operation' >&2 || true
    exit 1
  fi
  if [[ "${OP_STATUS}" == "ok" && "${STATE}" == "Running" && "${ACCESS}" == "ok" ]]; then
    break
  fi
  if ((SECONDS >= SETUP_DEADLINE)); then
    echo "Timed out waiting for cluster setup (op=${OP_STATUS}, state=${STATE}, access=${ACCESS})" >&2
    printf '%s\n' "${ENV_JSON}" | jq '.operation' >&2 || true
    exit 1
  fi
  sleep 3
done

KCTL="$(resolve_kubectl || true)"
if [[ -n "${KCTL}" && -f "${KUBECONFIG}" ]]; then
  "${KCTL}" --context "${CLUSTER}" -n ate-system wait --for=condition=complete job/rustfs-bucket-init --timeout=120s >/dev/null 2>&1 || true
fi

log "Generating Blank, Git Workspace, and Antigravity manifests from Studio UI code..."
MANIFESTS_JSON="$(REPO_ROOT="${REPO_ROOT}" CUSTOM_TASK_IMAGE="${CUSTOM_TASK_IMAGE}" node <<'NODE'
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const crypto = require('crypto');
const root = process.env.REPO_ROOT;
const ctx = {
  window: { AX_STUDIO: { server: true }, addEventListener: () => {} },
  document: { createElement: () => ({ style: {} }), activeElement: null, addEventListener: () => {} },
  localStorage: { getItem: () => null, setItem: () => {} },
  navigator: { platform: 'Linux' },
  location: { hash: '#/', search: '' },
  matchMedia: () => ({ matches: false, addEventListener: () => {} }),
  Promise, setTimeout, clearTimeout, Date, Math, JSON, Object, Array, String, Number, RegExp, Uint8Array, crypto, URL, encodeURIComponent, decodeURIComponent, btoa, atob, console,
};
ctx.window = Object.assign(ctx, ctx.window);
for (const f of ['core.js', 'api.js', 'live.js', 'live-nav.js', 'live-env.js', 'live-logs.js', 'live-settings.js', 'live-new.js']) {
  vm.runInNewContext(fs.readFileSync(path.join(root, 'ux', f), 'utf8'), ctx, { filename: f });
}

const taskImageOverride = (process.env.CUSTOM_TASK_IMAGE || '').trim();

const blank = ctx.liveNewDraft();
ctx.liveNewApplyPreset(blank, 'blank');
blank.nameEdited = true;
blank.name = 'e2e-blank';
if (taskImageOverride) blank.image = taskImageOverride;
blank.command = 'sh -c "echo E2E_BLANK_OK && sleep infinity"';
if (ctx.liveNewIssues(blank).length) throw new Error('blank issues: ' + ctx.liveNewIssues(blank).join(' | '));

const wsTask = ctx.liveNewDraft();
ctx.liveNewApplyPreset(wsTask, 'blank');
wsTask.nameEdited = true;
wsTask.name = 'e2e-ws';
if (taskImageOverride) wsTask.image = taskImageOverride;
wsTask.cpu = '1';
wsTask.memory = '1Gi';
wsTask.ws = 'new';
wsTask.git = [{ repo: 'https://github.com/octocat/Hello-World.git', ref: 'master', dir: '.', depth: '1' }];
wsTask.net = 'allow';
if (ctx.liveNewIssues(wsTask).length) throw new Error('wsTask issues: ' + ctx.liveNewIssues(wsTask).join(' | '));

const agy = ctx.liveNewDraft();
agy.nameEdited = true;
agy.name = 'e2e-agy';
agy.goal = 'Print hello.';
agy.creds[0].value = 'e2e-dummy-key';
agy.env.push({ name: 'GOOGLE_GEMINI_BASE_URL', value: 'http://127.0.0.1:9' });
if (ctx.liveNewIssues(agy).length) throw new Error('agy issues: ' + ctx.liveNewIssues(agy).join(' | '));

const agyWs = ctx.liveNewDraft();
agyWs.nameEdited = true;
agyWs.name = 'e2e-agy-ws';
agyWs.goal = 'Print hello.';
agyWs.creds[0].value = 'e2e-dummy-key';
agyWs.env.push({ name: 'GOOGLE_GEMINI_BASE_URL', value: 'http://127.0.0.1:9' });
agyWs.ws = 'new';
agyWs.git = [{ repo: 'https://github.com/octocat/Hello-World.git', ref: 'master', dir: '.', depth: '1' }];
if (ctx.liveNewIssues(agyWs).length) throw new Error('agyWs issues: ' + ctx.liveNewIssues(agyWs).join(' | '));

process.stdout.write(JSON.stringify({
  blankYAML: ctx.liveNewYAML(blank, 'text', {}),
  wsYAML: ctx.liveNewYAML(wsTask, 'text', {}),
  agyYAML: ctx.liveNewYAML(agy, 'text', {}),
  agyWsYAML: ctx.liveNewYAML(agyWs, 'text', {}),
  cred: agy.creds[0],
}));
NODE
)"

ax_exec_try() {
  local payload resp rc err out
  payload="$(jq -nc --arg stdin "$1" --argjson args "$2" '{program:"ax", args:$args, stdin:$stdin}')"
  if ! resp="$(studio_post "/api/ax/exec" "${payload}" 370)"; then
    return 1
  fi
  rc="$(printf '%s' "${resp}" | jq -r '.status')"
  if [[ "${rc}" != "0" ]]; then
    err="$(printf '%s' "${resp}" | jq -r '.stderr')"
    out="$(printf '%s' "${resp}" | jq -r '.stdout')"
    printf 'ax exec failed (status=%s): %s\n' "${rc}" "${err:-${out}}" >&2
    return 1
  fi
  return 0
}

wait_task_state_try() {
  local task="$1" want="$2" state="" deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    state="$(studio_get "/api/tasks/get?context=${CLUSTER}&atespace=default&name=${task}" 2>/dev/null | jq -r '.task.status.state // empty' || true)"
    [[ "${state}" == "${want}" ]] && return 0
    if [[ "${state}" == "TASK_STATE_CRASHED" && "${want}" != "TASK_STATE_CRASHED" ]]; then
      echo "task ${task} entered TASK_STATE_CRASHED:" >&2
      studio_get "/api/tasks/get?context=${CLUSTER}&atespace=default&name=${task}" 2>/dev/null | jq '.task.status' >&2 || true
      return 1
    fi
    sleep 1
  done
  echo "timed out waiting for ${task} state=${want} (last=${state})" >&2
  return 1
}

wait_task_deleted() {
  local task="$1" code="" deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -b "${COOKIE_JAR}" \
      "${STUDIO_URL}/api/tasks/get?context=${CLUSTER}&atespace=default&name=${task}" || true)"
    [[ "${code}" == "404" ]] && return 0
    sleep 1
  done
}

verify_warm_snapshot_match() {
  local ws_name="$1" task_name="$2" ws_msg="" task_msg="" ws_tag="" task_tag=""
  ws_msg="$(studio_get "/api/workspaces?context=${CLUSTER}&atespace=default" 2>/dev/null \
    | jq -r --arg n "${ws_name}" '.workspaces[] | select(.metadata.name==$n) | .status.conditions[]? | select(.type=="SnapshotReady") | .message' || true)"
  task_msg="$(studio_get "/api/tasks/get?context=${CLUSTER}&atespace=default&name=${task_name}" 2>/dev/null \
    | jq -r '.task.status.conditions[]? | select(.type=="WorkspaceReady") | .message' || true)"
  ws_tag="${ws_msg#Snapshot tag }"
  ws_tag="${ws_tag% ready}"
  task_tag="${task_msg#Workspace seeded from snapshot tag }"
  if [[ -z "${ws_tag}" || "${ws_tag}" == "${ws_msg}" || "${task_tag}" != "${ws_tag}" ]]; then
    echo "warm snapshot mismatch for ${task_name}: workspace='${ws_msg}' task='${task_msg}'" >&2
    return 1
  fi
  return 0
}

verify_studio_terminal() {
  local task="$1"
  STUDIO_URL="${STUDIO_URL}" CLUSTER="${CLUSTER}" TASK_NAME="${task}" node <<'NODE'
(async () => {
  const base = process.env.STUDIO_URL;
  const cluster = process.env.CLUSTER;
  const task = process.env.TASK_NAME;
  const sessId = 'e2e-term-' + Date.now();
  const boot = await fetch(`${base}/api/bootstrap`);
  if (!boot.ok) throw new Error(`bootstrap failed: ${boot.status}`);
  const setCookie = boot.headers.get('set-cookie') || '';
  const cookie = setCookie.split(';')[0];
  const { csrfToken } = await boot.json();
  if (!cookie || !csrfToken) throw new Error('missing session cookie or csrf token');

  const post = async (path, body) => {
    const res = await fetch(`${base}${path}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Cookie: cookie, 'X-AX-CSRF-Token': csrfToken },
      body: JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`POST ${path} failed (${res.status}): ${await res.text()}`);
    return res.json();
  };

  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(new Error('terminal E2E timed out')), 45000);
  try {
    const evRes = await fetch(`${base}/api/events`, { headers: { Cookie: cookie }, signal: ac.signal });
    if (!evRes.ok || !evRes.body) throw new Error(`GET /api/events failed: ${evRes.status}`);

    await post('/api/sessions/start', {
      id: sessId,
      args: ['--context', cluster, '-a', 'default', 'ssh', task],
      cols: 80,
      rows: 24,
    });

    // Split the marker in printf so echoed input never matches the real output.
    const sendCmd = () => post('/api/sessions/write', { id: sessId, data: "printf '%s_%s\\n' E2E TERM_OK\n" });
    setTimeout(() => { sendCmd().catch(() => {}); }, 1000);

    const reader = evRes.body.getReader();
    const dec = new TextDecoder();
    let buf = '';
    let out = '';
    let sentRetry = false;
    while (true) {
      const { done, value } = await reader.read();
      if (done) throw new Error(`SSE stream closed before marker; output=${JSON.stringify(out)}`);
      buf += dec.decode(value, { stream: true });
      let idx;
      while ((idx = buf.indexOf('\n\n')) >= 0) {
        const frame = buf.slice(0, idx);
        buf = buf.slice(idx + 2);
        for (const line of frame.split('\n')) {
          if (!line.startsWith('data: ')) continue;
          const msg = JSON.parse(line.slice(6));
          if (msg.type === 'sessionData' && msg.payload && msg.payload.id === sessId) {
            out += Buffer.from(msg.payload.data || '', 'base64').toString('utf8');
            if (out.includes('E2E_TERM_OK')) {
              await post('/api/sessions/close', { id: sessId }).catch(() => {});
              return;
            }
            if (!sentRetry && out.length > 0) {
              sentRetry = true;
              sendCmd().catch(() => {});
            }
          } else if (msg.type === 'sessionExit' && msg.payload && msg.payload.id === sessId) {
            throw new Error(`terminal exited early (status=${msg.payload.status}); output=${JSON.stringify(out)}`);
          }
        }
      }
    }
  } finally {
    clearTimeout(timer);
    ac.abort();
    await post('/api/sessions/close', { id: sessId }).catch(() => {});
  }
})().catch((err) => {
  console.error(err.stack || err.message || String(err));
  process.exit(1);
});
NODE
}

FAILURES=()

log "Check 1/4: Blank preset lifecycle (list -> logs -> PTY terminal -> suspend -> resume)..."
BLANK_YAML="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.blankYAML')"
if ax_exec_try "${BLANK_YAML}" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","apply","-f","-"]')" \
  && ax_exec_try "" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","resume","task","e2e-blank"]')" \
  && wait_task_state_try "e2e-blank" "TASK_STATE_RUNNING"; then
  LIST_HAS_BLANK="$(studio_get "/api/tasks?context=${CLUSTER}&atespace=default" 2>/dev/null | jq -r '[.tasks[] | select(.metadata.name=="e2e-blank")] | length' || true)"
  BLANK_LOGS_OK=false
  for _ in $(seq 1 30); do
    LOGS="$(studio_get "/api/tasks/logs?context=${CLUSTER}&atespace=default&name=e2e-blank" 2>/dev/null || true)"
    if printf '%s' "${LOGS}" | grep -q "E2E_BLANK_OK"; then
      BLANK_LOGS_OK=true
      break
    fi
    sleep 1
  done
  if [[ "${LIST_HAS_BLANK}" == "1" && "${BLANK_LOGS_OK}" == "true" ]] \
    && verify_studio_terminal "e2e-blank" \
    && studio_post "/api/tasks/suspend" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-blank"}')" 90 >/dev/null \
    && wait_task_state_try "e2e-blank" "TASK_STATE_SUSPENDED" \
    && studio_post "/api/tasks/resume" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-blank"}')" 90 >/dev/null \
    && wait_task_state_try "e2e-blank" "TASK_STATE_RUNNING"; then
    log "[PASS] Check 1/4: Blank preset lifecycle (list, logs, terminal, suspend/resume)"
  else
    dump_check_diag "Check 1" "e2e-blank"
    log "[FAIL] Check 1/4: Blank preset list, logs, terminal, or suspend/resume failed"
    FAILURES+=("Check 1 (Blank preset lifecycle)")
  fi
else
  dump_check_diag "Check 1" "e2e-blank"
  log "[FAIL] Check 1/4: Blank preset apply/resume failed"
  FAILURES+=("Check 1 (Blank preset lifecycle)")
fi
studio_post "/api/tasks/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-blank"}')" 90 >/dev/null 2>&1 || true
wait_task_deleted "e2e-blank"

log "Check 2/4: New Git Workspace + Gateway + warm snapshot tag hit..."
WS_YAML="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.wsYAML')"
if ax_exec_try "${WS_YAML}" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","apply","-f","-"]')"; then
  WS_PHASE="$(studio_get "/api/workspaces?context=${CLUSTER}&atespace=default" 2>/dev/null | jq -r '.workspaces[] | select(.metadata.name=="ws-e2e-ws") | .status.phase' || true)"
  TASK_GW="$(studio_get "/api/tasks/get?context=${CLUSTER}&atespace=default&name=e2e-ws" 2>/dev/null | jq -r '.task.spec.gateway.name // empty' || true)"
  GW_NAME="$(studio_get "/api/gateways/get?context=${CLUSTER}&atespace=default&name=gw-e2e-ws" 2>/dev/null | jq -r '.gateway.metadata.name // empty' || true)"
  if [[ "${WS_PHASE}" != "Ready" ]]; then
    echo "expected ws-e2e-ws phase=Ready, got '${WS_PHASE}'" >&2
    studio_get "/api/workspaces?context=${CLUSTER}&atespace=default" 2>/dev/null | jq '.workspaces[] | select(.metadata.name=="ws-e2e-ws")' >&2 || true
    dump_check_diag "Check 2" "e2e-ws"
    log "[FAIL] Check 2/4: Workspace did not reach Ready"
    FAILURES+=("Check 2 (New Git Workspace pre-warm)")
  elif [[ "${TASK_GW}" != "gw-e2e-ws" || "${GW_NAME}" != "gw-e2e-ws" ]]; then
    echo "expected gateway binding gw-e2e-ws, got task.spec.gateway.name='${TASK_GW}', gateway='${GW_NAME}'" >&2
    dump_check_diag "Check 2" "e2e-ws"
    log "[FAIL] Check 2/4: Gateway binding did not round-trip through Studio API"
    FAILURES+=("Check 2 (Gateway binding round-trip)")
  elif verify_warm_snapshot_match "ws-e2e-ws" "e2e-ws" \
    && ax_exec_try "" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","resume","task","e2e-ws"]')" \
    && wait_task_state_try "e2e-ws" "TASK_STATE_RUNNING"; then
    README_LINE="$(timeout 60 "${HOME_DIR}/.ax/bin/ax" --context "${CLUSTER}" ssh e2e-ws -- head -n 1 /workspace/README </dev/null | tr -d '\r' || true)"
    if printf '%s\n' "${README_LINE}" | grep -q "Hello World!"; then
      log "[PASS] Check 2/4: New Git Workspace + Gateway warm snapshot seeded (/workspace/README: ${README_LINE})"
    else
      echo "unexpected /workspace/README content: '${README_LINE}'" >&2
      dump_check_diag "Check 2" "e2e-ws"
      log "[FAIL] Check 2/4: Cloned repository missing /workspace/README"
      FAILURES+=("Check 2 (New Git Workspace clone content)")
    fi
  else
    dump_check_diag "Check 2" "e2e-ws"
    log "[FAIL] Check 2/4: Task with Git Workspace failed warm snapshot check or startup"
    FAILURES+=("Check 2 (New Git Workspace task start)")
  fi
else
  dump_check_diag "Check 2" "e2e-ws"
  log "[FAIL] Check 2/4: New Git Workspace manifest rejected by ax-server"
  FAILURES+=("Check 2 (New Git Workspace admission)")
fi
studio_post "/api/tasks/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-ws"}')" 90 >/dev/null 2>&1 || true
wait_task_deleted "e2e-ws"
studio_post "/api/workspaces/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"ws-e2e-ws"}')" 90 >/dev/null 2>&1 || true
studio_post "/api/gateways/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"gw-e2e-ws"}')" 90 >/dev/null 2>&1 || true

log "Check 3/4: Default Antigravity preset image pull + credential secret + runner startup..."
CRED_REQ="$(printf '%s' "${MANIFESTS_JSON}" | jq -c --arg c "${CLUSTER}" '{context:$c, name:.cred.secret, key:.cred.key, value:.cred.value}')"
CRED_SECRET="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.cred.secret')"
CRED_KEY="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.cred.key')"
AGY_YAML="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.agyYAML')"
if studio_post "/api/secrets/credential" "${CRED_REQ}" 60 >/dev/null \
  && [[ "$(studio_get "/api/secrets/credential/status?context=${CLUSTER}&name=${CRED_SECRET}&key=${CRED_KEY}" | jq -r '"\(.exists):\(.hasKey)"')" == "true:true" ]] \
  && ax_exec_try "${AGY_YAML}" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","apply","-f","-"]')" \
  && ax_exec_try "" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","resume","task","e2e-agy"]')" \
  && wait_task_state_try "e2e-agy" "TASK_STATE_RUNNING"; then
  AGY_VER="$(timeout 60 "${HOME_DIR}/.ax/bin/ax" --context "${CLUSTER}" ssh e2e-agy -- agy --version </dev/null | tr -d '\r' || true)"
  if [[ -n "${AGY_VER}" ]]; then
    log "[PASS] Check 3/4: Default Antigravity preset running (agy --version: ${AGY_VER})"
  else
    dump_check_diag "Check 3" "e2e-agy"
    log "[FAIL] Check 3/4: agy --version returned empty output"
    FAILURES+=("Check 3 (Default Antigravity preset agy binary)")
  fi
else
  dump_check_diag "Check 3" "e2e-agy"
  log "[FAIL] Check 3/4: Default Antigravity preset failed to pull or start"
  FAILURES+=("Check 3 (Default Antigravity preset image pull/start)")
fi
studio_post "/api/tasks/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-agy"}')" 90 >/dev/null 2>&1 || true
wait_task_deleted "e2e-agy"
studio_post "/api/gateways/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"gw-e2e-agy"}')" 90 >/dev/null 2>&1 || true

log "Check 4/4: Default Antigravity preset + New Git Workspace warm snapshot..."
AGY_WS_YAML="$(printf '%s' "${MANIFESTS_JSON}" | jq -r '.agyWsYAML')"
if ax_exec_try "${AGY_WS_YAML}" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","apply","-f","-"]')" \
  && verify_warm_snapshot_match "ws-e2e-agy-ws" "e2e-agy-ws" \
  && ax_exec_try "" "$(jq -nc --arg c "${CLUSTER}" '["--context",$c,"-a","default","resume","task","e2e-agy-ws"]')" \
  && wait_task_state_try "e2e-agy-ws" "TASK_STATE_RUNNING"; then
  AGY_WS_README="$(timeout 60 "${HOME_DIR}/.ax/bin/ax" --context "${CLUSTER}" ssh e2e-agy-ws -- head -n 1 /workspace/README </dev/null | tr -d '\r' || true)"
  if printf '%s\n' "${AGY_WS_README}" | grep -q "Hello World!"; then
    log "[PASS] Check 4/4: Antigravity + New Git Workspace warm snapshot seeded (/workspace/README: ${AGY_WS_README})"
  else
    echo "unexpected /workspace/README content: '${AGY_WS_README}'" >&2
    dump_check_diag "Check 4" "e2e-agy-ws"
    log "[FAIL] Check 4/4: Antigravity + New Git Workspace missing /workspace/README"
    FAILURES+=("Check 4 (Antigravity + New Git Workspace clone content)")
  fi
else
  dump_check_diag "Check 4" "e2e-agy-ws"
  log "[FAIL] Check 4/4: Antigravity + New Git Workspace failed"
  FAILURES+=("Check 4 (Antigravity + New Git Workspace)")
fi
studio_post "/api/tasks/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"e2e-agy-ws"}')" 90 >/dev/null 2>&1 || true
wait_task_deleted "e2e-agy-ws"
studio_post "/api/workspaces/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"ws-e2e-agy-ws"}')" 90 >/dev/null 2>&1 || true
studio_post "/api/gateways/delete" "$(jq -nc --arg c "${CLUSTER}" '{context:$c,atespace:"default",name:"gw-e2e-agy-ws"}')" 90 >/dev/null 2>&1 || true

DIAG_JSON="$(studio_get "/api/env/diagnostics?context=${CLUSTER}" || true)"
if [[ -z "${DIAG_JSON}" ]] || printf '%s' "${DIAG_JSON}" | grep -q "e2e-dummy-key"; then
  echo "diagnostics endpoint failed or leaked secret value" >&2
  FAILURES+=("Diagnostics check")
fi

if ((${#FAILURES[@]} > 0)); then
  log "Studio E2E FAILED (${#FAILURES[@]} failed): ${FAILURES[*]}"
  exit 1
fi

log "Studio E2E PASSED (4/4 checks green)."
