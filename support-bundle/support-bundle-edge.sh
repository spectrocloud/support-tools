#!/bin/bash
# Copyright 2024 Spectro Cloud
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

SB_VERSION=20251117+16d5f3c

# set -e
# set -x

DEFAULT_KUBECONFIG="/run/kubeconfig"

JOURNALD_LOGS=(
  # edge-cluster
  stylus-agent stylus-operator palette-tui
  # agent-mode
  spectro-stylus-agent spectro-stylus-operator spectro-init spectro-palette-agent-start spectro-palette-agent-initramfs spectro-palette-agent-boot spectro-palette-agent-network spectro-palette-agent-bootstrap
  # system
  systemd-timesyncd chronyd
  # k8s
  containerd spectro-containerd kubelet k3s k3s-agent rke2-server rke2-agent
  # Canonical Kubernetes (snap-based) common units
  k8s.kubelet k8s.kube-apiserver k8s.kube-controller-manager k8s.kube-scheduler k8s.kube-proxy
  snap.k8s.kubelet snap.k8s.kube-apiserver snap.k8s.kube-controller-manager snap.k8s.kube-scheduler snap.k8s.kube-proxy
  # Kairos specific services
  cos-setup-boot
  )

SYSTEM_NAMESPACES=(amd-gpu-operator capa-system capi-kubeadm-bootstrap-system capi-kubeadm-control-plane-system capi-system capi-webhook-system cert-manager default gpu-operator grafana harbor headlamp keycloak konveyor-forklift kube-system kube-public kubernetes-dashboard kubevirt launchpad-ai longhorn-system metallb-system os-patch palette-system piraeus-system reach-system rook-ceph spectro-system spectro-task system-upgrade traefik victoria-metrics vm-dashboard zot-system)
# Enterprise (self-hosted Palette / VerteX) and PCG clusters only collect from the Spectro namespaces below.
# Reference: https://docs.spectrocloud.com/architecture/palette-namespaces-pods/
ENTERPRISE_NAMESPACES=(capi-webhook-system cert-manager cp-system hubble-system imageswap-system ingress-nginx ingress-traefik jet-system kube-public kube-system os-patch palette-system piraeus-system reach-system spectro-mgmt ui-system zot-system)
PCG_NAMESPACES=(capi-webhook-system cert-manager jet-system kube-public kube-system os-patch palette-system reach-system)
# Namespaces passed with -n
EXTRA_NAMESPACES=()

API_RESOURCES=(apiservices clusterroles clusterrolebindings crds csr mutatingwebhookconfigurations namespaces nodes priorityclasses pv storageclasses validatingwebhookconfigurations volumeattachments)

API_RESOURCES_NAMESPACED=(apiservices configmaps cronjobs daemonsets deployments endpoints endpointslices events hpa ingress jobs leases limitranges networkpolicies poddisruptionbudgets pods pvc replicasets resourcequotas roles rolebindings services serviceaccounts statefulsets)

VAR_LOG_LINES=500000

function load-env() {
  if [ -f /etc/spectro/environment ]; then
    . /etc/spectro/environment
  fi
  export PATH=$PATH:$STYLUS_ROOT/usr/bin:$STYLUS_ROOT/usr/sbin:$STYLUS_ROOT/usr/local/bin
}

function timestamp() {
  date "+%Y-%m-%d %H:%M:%S"
}

function techo() {
  echo "$(timestamp): $*"
}

# Set by check-api-server(); when the API server cannot be reached at all we
# still collect everything that reads from disk instead of aborting.
SKIP_K8S_COLLECTION=false
API_UNREACHABLE_REASON=""

API_PROBE_TIMEOUT="${API_PROBE_TIMEOUT:-20}"

# check-api-server distinguishes "the API server is unusable" from "this user is
# denied by RBAC". Both make `kubectl auth can-i` answer "no", but they need very
# different actions from the operator -- and an expired control-plane certificate
# (the single most common cause here) is precisely when the host-side contents of
# this bundle matter most.
function check-api-server() {
  local OUT RC BIN TIMEOUT_CMD=""
  BIN="$KUBECTL_BIN"
  [[ -n "$BIN" && -x "$BIN" ]] || BIN="$(type -P kubectl 2>/dev/null)"
  if [[ -z "$BIN" ]]; then
    API_UNREACHABLE_REASON="kubectl not found"
    return 1
  fi
  if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_CMD="timeout ${API_PROBE_TIMEOUT}"
  fi
  OUT="$(${TIMEOUT_CMD} "$BIN" version -o json --request-timeout="${API_PROBE_TIMEOUT}s" 2>&1 >/dev/null)"
  RC=$?
  if [[ $RC -eq 0 ]]; then
    return 0
  fi

  if [[ $RC -eq 124 ]]; then
    API_UNREACHABLE_REASON="API server did not answer within ${API_PROBE_TIMEOUT}s"
    [[ -n "$OUT" ]] && API_UNREACHABLE_REASON="${API_UNREACHABLE_REASON}: ${OUT}"
    return 1
  fi

  case "$OUT" in
    *"certificate has expired"*|*"certificate is not yet valid"*)
      API_UNREACHABLE_REASON="control-plane certificate expired or not yet valid" ;;
    *x509*|*"tls: "*)
      API_UNREACHABLE_REASON="TLS verification against the API server failed" ;;
    *Unauthorized*|*"error: You must be logged in"*)
      API_UNREACHABLE_REASON="credentials rejected by the API server (expired client certificate or bad kubeconfig)" ;;
    *"kubectl not found"*|*"command not found"*)
      API_UNREACHABLE_REASON="kubectl not found" ;;
    *"Config not found"*|*"error loading config"*|*"invalid configuration"*|*"no configuration has been provided"*)
      API_UNREACHABLE_REASON="kubeconfig unusable (${KUBECONFIG:-unset})" ;;
    *"connection refused"*|*"no route to host"*|*"no such host"*|*"i/o timeout"*|*"deadline exceeded"*|*"was refused"*|*"EOF"*)
      API_UNREACHABLE_REASON="API server not reachable on the network" ;;
    *)
      API_UNREACHABLE_REASON="kubectl version exited ${RC}" ;;
  esac

  [[ -n "$OUT" ]] && API_UNREACHABLE_REASON="${API_UNREACHABLE_REASON}: ${OUT}"
  return 1
}

function api-server-gate() {
  if check-api-server; then
    return 0
  fi
  SKIP_K8S_COLLECTION=true
  techo "[!] API server unusable: ${API_UNREACHABLE_REASON}"
  techo "[!] Skipping cluster-resource collection; host-level data is still collected and archived."
  {
    echo "RBAC / Namespace Coverage Summary"
    echo "Generated: $(timestamp)"
    echo ""
    echo "API server unusable - cluster-scoped and namespaced resource collection skipped."
    echo "Reason: ${API_UNREACHABLE_REASON}"
    echo ""
    echo "This is NOT an RBAC problem. Everything collected from the host filesystem,"
    echo "journald, crictl and the on-disk certificates is still present in this bundle."
  } | tee "${TMPDIR}/namespace-coverage.txt"
  return 1
}

function api-server-usable() {
  [[ "${SKIP_K8S_COLLECTION}" != "true" ]]
}

function can-i-list() {
  local RESOURCE="$1"
  local NS="${2:-}"
  if [[ -n "$NS" ]]; then
    [[ "$(kubectl auth can-i list "$RESOURCE" -n "$NS" 2>/dev/null)" == "yes" ]]
  else
    [[ "$(kubectl auth can-i list "$RESOURCE" 2>/dev/null)" == "yes" ]]
  fi
}

function can-list-pods-in-namespace() {
  local NS="$1"
  can-i-list pods "$NS"
}

function rbac-error-message() {
  local NS_LIST="$*"
  cat <<EOF
ERROR: Cannot list pods in namespace(s): ${NS_LIST}

The user running this script does not have permission to list pods in one or
more targeted namespaces. Support bundles require pod access for meaningful
diagnostics.

Action: Check the ClusterRole or Role attached to the user or service account
        running this script. Ensure it grants at least 'list' (and 'get') on
        pods in the affected namespaces, for example:

          rules:
          - apiGroups: [""]
            resources: [pods]
            verbs: [get, list]

Archiving the host-level data collected so far, then exiting.
EOF
}

function cluster-rbac-error-message() {
  local RESOURCE_LIST="$*"
  cat <<EOF
ERROR: Cannot list cluster-scoped resource(s): ${RESOURCE_LIST}

The user running this script does not have permission to list one or more
cluster-scoped resources required for a complete support bundle.

Action: Check the ClusterRole attached to the user or service account running
        this script. Ensure it grants at least 'list' (and 'get') on the denied
        resources, for example:

          rules:
          - apiGroups: [""]
            resources: [namespaces, nodes]
            verbs: [get, list]
          - apiGroups: [apiextensions.k8s.io]
            resources: [customresourcedefinitions]
            verbs: [get, list]

Archiving the host-level data collected so far, then exiting.
EOF
}

function validate-namespace-coverage() {
  if ! api-server-usable; then
    return
  fi

  local -a COLLECT_NAMESPACES=()
  local -a SKIPPED_NAMESPACES=()
  local -a RBAC_FAILURES=()
  local -a CLUSTER_RBAC_OK=()
  local -a CLUSTER_RBAC_FAILURES=()
  local -a REQUIRED_CLUSTER_LIST=(
    namespaces
    nodes
    customresourcedefinitions.apiextensions.k8s.io
  )
  local NS REASON RESOURCE

  for RESOURCE in "${REQUIRED_CLUSTER_LIST[@]}"; do
    if can-i-list "$RESOURCE"; then
      CLUSTER_RBAC_OK+=("$RESOURCE")
    else
      CLUSTER_RBAC_FAILURES+=("$RESOURCE")
    fi
  done

  for NS in "${SYSTEM_NAMESPACES[@]}"; do
    if ! kubectl get ns "$NS" >/dev/null 2>&1; then
      SKIPPED_NAMESPACES+=("${NS}|namespace not found")
      continue
    fi

    if ! can-list-pods-in-namespace "$NS"; then
      RBAC_FAILURES+=("$NS")
      continue
    fi

    COLLECT_NAMESPACES+=("$NS")
  done

  {
    echo "RBAC / Namespace Coverage Summary"
    echo "Generated: $(timestamp)"
    echo ""
    echo "Cluster-scoped permissions"
    printf "%-12s %-50s %s\n" "STATUS" "RESOURCE" "NOTES"
    printf "%-12s %-50s %s\n" "------" "--------" "-----"
    for RESOURCE in "${CLUSTER_RBAC_OK[@]}"; do
      printf "%-12s %-50s %s\n" "ALLOWED" "$RESOURCE" "can list"
    done
    for RESOURCE in "${CLUSTER_RBAC_FAILURES[@]}"; do
      printf "%-12s %-50s %s\n" "DENIED" "$RESOURCE" "cannot list (RBAC)"
    done
    echo ""
    echo "Namespace coverage"
    printf "%-12s %-40s %s\n" "STATUS" "NAMESPACE" "NOTES"
    printf "%-12s %-40s %s\n" "------" "---------" "-----"
    for NS in "${COLLECT_NAMESPACES[@]}"; do
      printf "%-12s %-40s %s\n" "COLLECT" "$NS" "accessible"
    done
    for ENTRY in "${SKIPPED_NAMESPACES[@]}"; do
      NS="${ENTRY%%|*}"
      REASON="${ENTRY#*|}"
      printf "%-12s %-40s %s\n" "SKIP" "$NS" "$REASON"
    done
    for NS in "${RBAC_FAILURES[@]}"; do
      printf "%-12s %-40s %s\n" "DENIED" "$NS" "cannot list pods (RBAC)"
    done
    echo ""
    echo "Cluster resources allowed: ${#CLUSTER_RBAC_OK[@]}"
    echo "Cluster resources denied:  ${#CLUSTER_RBAC_FAILURES[@]}"
    echo "Namespaces to collect:     ${#COLLECT_NAMESPACES[@]}"
    echo "Namespaces skipped:        ${#SKIPPED_NAMESPACES[@]}"
    if [[ ${#RBAC_FAILURES[@]} -gt 0 ]]; then
      echo "Namespaces denied:         ${#RBAC_FAILURES[@]}"
    fi
  } | tee "${TMPDIR}/namespace-coverage.txt"

  techo "Namespace coverage summary written to namespace-coverage.txt"

  if [[ ${#CLUSTER_RBAC_FAILURES[@]} -gt 0 ]]; then
    cluster-rbac-error-message "${CLUSTER_RBAC_FAILURES[*]}"
    archive
    cleanup
    exit 1
  fi

  if [[ ${#RBAC_FAILURES[@]} -gt 0 ]]; then
    rbac-error-message "${RBAC_FAILURES[*]}"
    archive
    cleanup
    exit 1
  fi

  if [[ ${#COLLECT_NAMESPACES[@]} -eq 0 ]]; then
    techo "ERROR: No namespaces available for collection after coverage validation."
    techo "Action: Verify cluster access and that at least one targeted namespace exists and is accessible."
    archive
    cleanup
    exit 1
  fi

  SYSTEM_NAMESPACES=("${COLLECT_NAMESPACES[@]}")
}

function setup() {
  TMPDIR_BASE=$(mktemp -d $MKTEMP_BASEDIR) || { techo 'Creating temporary directory failed, please check options'; exit 1; }
  techo "Created temporary directory: $TMPDIR_BASE"
  if ! command -v hostname 2>&1 >/dev/null; then
    techo "Hostname doesn't exist in the node. Using date timestamp instead !"
    LOGNAME="$(date +'%Y-%m-%d_%H_%M_%S')"
  else
    LOGNAME="$(hostname)-$(date +'%Y-%m-%d_%H_%M_%S')"
  fi

  TMPDIR="${TMPDIR_BASE}/${LOGNAME}"
  mkdir -p "$TMPDIR" || { echo "Failed to create temporary log directory $TMPLOG_DIR"; exit 1; }

  # Save original file descriptors before redirecting
  exec 3>&1 4>&2
  exec > >(tee -a "$TMPDIR/console.log") 2>&1
  techo "Collecting logs in $TMPDIR"
  techo "Support Bundle Version: $SB_VERSION" > "$TMPDIR/.support-bundle"
}

function canonical-k8s-setup() {
  CK8S_CURRENT_DIR="/var/snap/k8s/current"
  CK8S_COMMON_DIR="/var/snap/k8s/common"

  # Configure CRI for Canonical k8s snap if available
  if [ -z "${CRI_CONFIG_FILE}" ] && [ -f "${CK8S_CURRENT_DIR}/args/crictl.yaml" ]; then
    export CRI_CONFIG_FILE="${CK8S_CURRENT_DIR}/args/crictl.yaml"
    techo "Using Canonical k8s crictl config at ${CRI_CONFIG_FILE}"
  elif [ -z "${CONTAINER_RUNTIME_ENDPOINT}" ] && [ -S "${CK8S_COMMON_DIR}/run/containerd.sock" ]; then
    export CONTAINER_RUNTIME_ENDPOINT="unix://${CK8S_COMMON_DIR}/run/containerd.sock"
    techo "Using Canonical k8s containerd socket at ${CONTAINER_RUNTIME_ENDPOINT}"
  elif [ -z "${CONTAINER_RUNTIME_ENDPOINT}" ] && [ -S "/run/containerd/containerd.sock" ]; then
    export CONTAINER_RUNTIME_ENDPOINT="unix:///run/containerd/containerd.sock"
    techo "Using default containerd socket at ${CONTAINER_RUNTIME_ENDPOINT}"
  fi
}

function defaults() {
  CRICTL_FLAGS+=" --tail=${VAR_LOG_LINES}"
  techo "Using Crictl flags: ${CRICTL_FLAGS}"
  
  if [ -z "$JOURNALD_FLAGS" ]; then
    JOURNALD_FLAGS+=" -n ${VAR_LOG_LINES}"
    techo "No number of log lines defined for collection. Collecting last 500k log lines from journald and crictl logs"
  else
    techo "Using Journald flags: ${JOURNALD_FLAGS}"
  fi
}

# Mask credentials in every collected text file before archiving:
# registry passwords, auth / identity tokens, .dockerconfigjson, token/JWT/
# API-key/client-secret/private-key fields (including Palette edgeHostToken),
# https://user:pass@host, curl -u user:pass and Authorization: Basic|Bearer
# headers. The escaped-YAML rule also masks keys inside Helm release manifest
# strings after decoding the release payload.
# Only values are replaced (keys stay), so the bundle still shows which settings
# have credentials configured. Covers YAML (stylus /oem registry blocks, pack
# values in CRs), TOML (containerd registry auth), JSON (incl. escaped
# annotations) and KEY=value. Uses grep + sed only, so it also runs on hosts
# without python. console.log is skipped: tee is still writing it and it only
# holds this script's own output.
function redaction-rules() {
  cat <<'EOF'
s/(\\?"([A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key)[A-Za-z0-9_.-]*|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)\\?"[[:space:]]*:[[:space:]]*\\?")(\\.|[^"\\])+(\\?")/\1REDACTED\5/Ig
s/^([[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key)[A-Za-z0-9_.-]*|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)[[:space:]]*:[[:space:]]+)("([^"\\]|\\.)*"|'[^']+'|[^"'[:space:]|>].*)$/\1REDACTED/I
s/^([[:space:]]*([A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key)[A-Za-z0-9_.-]*|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)[[:space:]]*=[[:space:]]*)("([^"\\]|\\.)*"|'[^']+')/\1"REDACTED"/I
s/(^|[^A-Za-z0-9_.-])(([A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key)[A-Za-z0-9_.-]*|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)=)(\\"([^"\\]|\\.)*\\"|"([^"\\]|\\.)*"|'[^']*'|(\\[^n]|[^[:space:]"',;&\\])+)/\1\2REDACTED/Ig
s/(\\n[[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key)[A-Za-z0-9_.-]*|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)[[:space:]]*:[[:space:]]*)("([^"\\]|\\.)*"|'[^']*'|(\\[^n]|[^"\\])+)/\1REDACTED/gI
s#(://[^/[:space:]:@"'\\]+):[^/[:space:]@"'\\]+@#\1:REDACTED@#g
s/((^|[[:space:]])(-u|--user)([[:space:]]+|=)['"]?[^:[:space:]'"]+:)(\\"|[^[:space:]'"\\])+/\1REDACTED/g
s/(authorization:[[:space:]]*(basic|bearer)[[:space:]]+)[A-Za-z0-9+\/=._~-]+/\1REDACTED/Ig
EOF
}

function redact-block-scalars() {
  local file="$1" tmp
  [ -f "$file" ] || return 0
  if ! grep -qiE '^[[:space:]]*(-[[:space:]]+)?[A-Za-z0-9_.-]*(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key|auth|identity_token|\.?dockerconfigjson|\.?dockercfg)[A-Za-z0-9_.-]*[[:space:]]*:([[:space:]]*$|[[:space:]]*[|>])' "$file" 2>/dev/null; then
    return 0
  fi
  tmp=$(mktemp) || return 1
  if ! awk '
    function indent_of(s) {
      if (match(s, /^[[:space:]]*/)) return RLENGTH
      return 0
    }
    function is_sensitive_key(k,   lower) {
      lower = tolower(k)
      return lower ~ /(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key|auth|identity_token|dockerconfigjson|dockercfg)/
    }
    function process(line,   idx, key, rest, indent, trimmed) {
      if (in_block) {
        if (line ~ /^[[:space:]]*$/) return line
        indent = indent_of(line)
        if (indent > block_indent) return substr(line, 1, indent) "# REDACTED"
        in_block = 0
      }
      idx = index(line, ":")
      if (idx > 0) {
        key = substr(line, 1, idx - 1)
        rest = substr(line, idx + 1)
        sub(/^[[:space:]]*(-[[:space:]]+)?/, "", key)
        sub(/[[:space:]]+$/, "", key)
        trimmed = rest
        sub(/^[[:space:]]+/, "", trimmed)
        sub(/[[:space:]]+$/, "", trimmed)
        if (key !~ /[[:space:]]/ && is_sensitive_key(key) && (trimmed == "" || trimmed ~ /^[|>][-+0-9]*([[:space:]]+#.*)?$/)) {
          in_block = 1
          block_indent = indent_of(line)
          return substr(line, 1, idx) " REDACTED"
        }
      }
      return line
    }
    BEGIN { in_block = 0; block_indent = 0 }
    { print process($0) }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! cat "$tmp" > "$file"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  return 0
}

function redact-credentials() {
  local root="${1:-$TMPDIR}"
  local rules files file
  rules=$(mktemp) || {
    techo "ERROR: could not create redaction rules file; credentials were NOT redacted"
    return 1
  }
  if ! redaction-rules > "$rules" || [ ! -s "$rules" ]; then
    rm -f "$rules"
    techo "ERROR: could not generate redaction rules; credentials were NOT redacted"
    return 1
  fi
  files=$(mktemp) || {
    rm -f "$rules"
    techo "ERROR: could not create redaction file list; credentials were NOT redacted"
    return 1
  }
  grep -rlI --null --exclude=console.log \
      -iE 'passw|auth|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key|dockerconfigjson|dockercfg|dockerc|://[^/[:space:]]+:[^/[:space:]]+@|(-u|--user)[[:space:]=]+[^[:space:]:]+:' "$root" > "$files" 2>/dev/null
  local grep_status=$?
  if [ "$grep_status" -gt 1 ]; then
    rm -f "$rules" "$files"
    techo "ERROR: credential redaction file scan failed"
    return 1
  fi

  # This script can run from a macOS workstation. BSD sed needs an explicit
  # (empty) backup suffix after -i; GNU sed takes none.
  local inplace=(-i)
  if ! sed --version >/dev/null 2>&1; then
    inplace=(-i '')
  fi

  techo "Redacting credentials in collected files"
  if ! xargs -0 -r sed -E "${inplace[@]}" -f "$rules" < "$files"; then
    rm -f "$rules" "$files"
    techo "ERROR: credential redaction reported errors"
    return 1
  fi
  while IFS= read -r -d '' file; do
    if ! redact-block-scalars "$file"; then
      rm -f "$rules" "$files"
      techo "ERROR: credential block-scalar redaction failed for $(basename "$file")"
      return 1
    fi
  done < "$files"
  rm -f "$rules" "$files"
  return 0
}

# Decode base64 from stdin. GNU and BSD base64 disagree on the decode flag.
function b64-decode() {
  if printf 'QQ==' | base64 --decode >/dev/null 2>&1; then
    base64 --decode
  else
    base64 -D
  fi
}

function b64-encode() {
  local out
  if ! out=$(base64); then return 1; fi
  printf '%s' "$out" | tr -d '\n'
}

function is-gzip-file() {
  [ "$(head -c 2 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \t\n')" = "1f8b" ]
}

function json-structure-valid() {
  local file="$1"
  awk '
    BEGIN { depth = 0; instring = 0; esc = 0; bad = 0 }
    {
      n = split($0, chars, "")
      for (i = 1; i <= n; i++) {
        c = chars[i]
        if (instring) {
          if (esc) { esc = 0; continue }
          if (c == "\\") { esc = 1; continue }
          if (c == "\"") { instring = 0; continue }
          if (c ~ /[\t\r\n]/) bad = 1
          continue
        }
        if (c == "\"") { instring = 1; continue }
        if (c == "{" || c == "[") { depth++; continue }
        if (c == "}" || c == "]") {
          depth--
          if (depth < 0) bad = 1
          continue
        }
        if (c ~ /[[:space:]:,]/) continue
        if (c ~ /[-+0-9.eEtruefalsn]/) continue
        bad = 1
      }
    }
    END {
      if (instring || esc || depth != 0 || bad) exit 1
    }
  ' "$file" 2>/dev/null
}

# Redact block-scalar bodies inside the JSON-escaped manifest string of a
# Helm release payload. Works on literal "\n" line separators so the JSON
# string stays valid and sibling manifest lines are preserved.
function redact-escaped-block-scalars() {
  awk '
    function indent_of(s) {
      if (match(s, /^[[:space:]]*/)) return RLENGTH
      return 0
    }
    function is_sensitive_key(k,   lower) {
      lower = tolower(k)
      return lower ~ /(password|passwd|token|jwt|api[-_]?key|client[-_]?secret|private[-_]?key|tls[-_.]key|auth|identity_token|dockerconfigjson|dockercfg)/
    }
    function process_part(line,   idx, key, rest, indent, trimmed) {
      if (in_block) {
        if (line ~ /^[[:space:]]*$/) return line
        indent = indent_of(line)
        if (indent > block_indent) return substr(line, 1, indent) "# REDACTED"
        in_block = 0
      }
      idx = index(line, ":")
      if (idx > 0) {
        key = substr(line, 1, idx - 1)
        rest = substr(line, idx + 1)
        sub(/^[[:space:]]*(-[[:space:]]+)?/, "", key)
        sub(/[[:space:]]+$/, "", key)
        trimmed = rest
        sub(/^[[:space:]]+/, "", trimmed)
        sub(/[[:space:]]+$/, "", trimmed)
        if (key !~ /[[:space:]]/ && is_sensitive_key(key) && (trimmed == "" || trimmed ~ /^[|>][-+0-9]*([[:space:]]+#.*)?$/)) {
          in_block = 1
          block_indent = indent_of(line)
          return substr(line, 1, idx) " REDACTED"
        }
      }
      return line
    }
    BEGIN { in_block = 0; block_indent = 0 }
    {
      n = split($0, parts, /\\n/)
      out = ""
      for (i = 1; i <= n; i++) {
        if (i > 1) out = out "\\n"
        out = out process_part(parts[i])
      }
      print out
    }
  '
}

# Decode a Helm release secret value (kubernetes base64, optional inner Helm
# base64, optional gzip), redact credential fields in the release JSON and
# rendered manifest, then re-encode with the same layers. Prints REDACTED when
# the value cannot be decoded or redacted, so the original payload is never
# left in the bundle.
function redact-helm-release-value() {
  local value="$1" rules="$2"
  local tmpd d1 d2 payload was_gzip=0 layers=1 encoded size gz_status
  local max_value_chars=4194304 max_bytes=33554432
  if [ "${#value}" -gt "$max_value_chars" ]; then
    printf 'REDACTED\n'; return 0
  fi
  tmpd=$(mktemp -d) || { printf 'REDACTED\n'; return 0; }
  d1="$tmpd/d1"
  d2="$tmpd/d2"

  if ! printf '%s' "$value" | b64-decode > "$d1" 2>/dev/null || [ ! -s "$d1" ]; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if is-gzip-file "$d1" || grep -q '^[[:space:]]*{' "$d1" 2>/dev/null; then
    payload="$d1"
  else
    if ! b64-decode < "$d1" > "$d2" 2>/dev/null || [ ! -s "$d2" ]; then
      rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
    fi
    layers=2
    if is-gzip-file "$d2" || grep -q '^[[:space:]]*{' "$d2" 2>/dev/null; then
      payload="$d2"
    else
      rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
    fi
  fi

  if is-gzip-file "$payload"; then
    was_gzip=1
    if command -v timeout >/dev/null 2>&1; then
      timeout 30 gzip -dc "$payload" 2>/dev/null | head -c $((max_bytes + 1)) > "$tmpd/json"
    else
      gzip -dc "$payload" 2>/dev/null | head -c $((max_bytes + 1)) > "$tmpd/json"
    fi
    gz_status=${PIPESTATUS[0]}
    size=$(wc -c < "$tmpd/json" 2>/dev/null | tr -d ' ')
    if [ "$gz_status" -ne 0 ] || [ -z "$size" ] || [ "$size" -eq 0 ] || [ "$size" -gt "$max_bytes" ]; then
      rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
    fi
  elif ! cp "$payload" "$tmpd/json"; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if ! grep -q '^[[:space:]]*{' "$tmpd/json" 2>/dev/null; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if ! redact-escaped-block-scalars < "$tmpd/json" > "$tmpd/preblock"; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if ! sed -E -f "$rules" "$tmpd/preblock" > "$tmpd/redacted" 2>/dev/null; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if ! json-structure-valid "$tmpd/redacted"; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if [ "$was_gzip" -eq 1 ]; then
    if ! gzip -c "$tmpd/redacted" > "$tmpd/payload" 2>/dev/null; then
      rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
    fi
  elif ! cp "$tmpd/redacted" "$tmpd/payload"; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if ! encoded=$(b64-encode < "$tmpd/payload") || [ -z "$encoded" ]; then
    rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
  fi
  if [ "$layers" -eq 2 ]; then
    if ! encoded=$(printf '%s' "$encoded" | b64-encode) || [ -z "$encoded" ]; then
      rm -rf "$tmpd"; printf 'REDACTED\n'; return 0
    fi
  fi
  rm -rf "$tmpd"
  printf '%s\n' "$encoded"
}

function redact-helm-release-secrets() {
  local root="${1:-$TMPDIR}"
  local secrets_dir="$root/k8s/cluster-resources/secrets"
  local release_scalar_re="^[\"']?([A-Za-z0-9+/=]+)[\"']?$"
  local rules file line tmp data_indent skip_indent indent indent_text rest trimmed value new_value write_failed
  [ -d "$secrets_dir" ] || return 0
  rules=$(mktemp) || {
    techo "ERROR: could not create redaction rules file; refusing to archive Helm release secrets"
    return 1
  }
  if ! redaction-rules > "$rules" || [ ! -s "$rules" ]; then
    rm -f "$rules"
    techo "ERROR: could not generate redaction rules; refusing to archive Helm release secrets"
    return 1
  fi
  techo "Redacting Helm release secret payloads"
  for file in "$secrets_dir"/*.yaml; do
    [ -f "$file" ] || continue
    tmp=$(mktemp) || {
      rm -f "$rules"
      techo "ERROR: could not create temp file for Helm secret redaction"
      return 1
    }
    data_indent=-1
    skip_indent=-1
    write_failed=0
    while IFS= read -r line || [ -n "$line" ]; do
      if [ "$skip_indent" -ge 0 ]; then
        if [[ "$line" =~ ^[[:space:]]*$ ]]; then
          printf '\n' >> "$tmp" || { write_failed=1; break; }
          continue
        fi
        if [[ "$line" =~ ^([[:space:]]*) ]]; then
          indent_text="${BASH_REMATCH[1]}"
        else
          indent_text=""
        fi
        indent=${#indent_text}
        if [ "$indent" -gt "$skip_indent" ]; then
          printf '%s# REDACTED\n' "$indent_text" >> "$tmp" || { write_failed=1; break; }
          continue
        fi
        skip_indent=-1
      fi
      if [ "$data_indent" -ge 0 ] && [[ ! "$line" =~ ^[[:space:]]*$ ]]; then
        if [[ "$line" =~ ^([[:space:]]*) ]]; then indent_text="${BASH_REMATCH[1]}"; else indent_text=""; fi
        if [ "${#indent_text}" -le "$data_indent" ]; then
          data_indent=-1
        fi
      fi
      if [[ "$line" =~ ^([[:space:]]*)data:[[:space:]]*$ ]]; then
        data_indent=${#BASH_REMATCH[1]}
        printf '%s\n' "$line" >> "$tmp" || { write_failed=1; break; }
        continue
      fi
      if [[ "$line" =~ ^([[:space:]]*)release:[[:space:]]*(.*)$ ]]; then
        indent_text="${BASH_REMATCH[1]}"
        indent=${#indent_text}
        rest="${BASH_REMATCH[2]}"
        rest="${rest%"${rest##*[![:space:]]}"}"
        if [ "$indent" -eq 0 ] || { [ "$data_indent" -ge 0 ] && [ "$indent" -gt "$data_indent" ]; }; then
          if [[ "$rest" =~ $release_scalar_re ]]; then
            value="${BASH_REMATCH[1]}"
            new_value=$(redact-helm-release-value "$value" "$rules")
            if [ -z "$new_value" ]; then new_value="REDACTED"; fi
            line="${indent_text}release: ${new_value}"
          else
            trimmed="${rest}"
            line="${indent_text}release: REDACTED"
            if [[ "$trimmed" == "" || "$trimmed" =~ ^[\|\>][-+0-9]*([[:space:]]+#.*)?$ ]]; then
              skip_indent=$indent
            fi
          fi
        fi
      fi
      printf '%s\n' "$line" >> "$tmp" || { write_failed=1; break; }
    done < "$file"
    if [ "$write_failed" -eq 1 ] || ! cat "$tmp" > "$file"; then
      : > "$file" 2>/dev/null || true
      rm -f "$tmp" "$rules"
      techo "ERROR: Helm release redaction failed for $(basename "$file")"
      return 1
    fi
    rm -f "$tmp"
  done
  rm -f "$rules"
  return 0
}

function archive() {
  techo "Creating archive ${LOGNAME}.tar.gz"
  techo "Please upload the support bundle to the support ticket"

  if ! redact-credentials "$TMPDIR" || ! redact-helm-release-secrets "$TMPDIR"; then
    techo "ERROR: credential redaction failed; not creating the support bundle archive"
    exec 1>&3 2>&4
    return 1
  fi
  
  # Restore original fds to close tee pipe and flush console.log
  exec 1>&3 2>&4
  
  tar -czf "${TMPDIR_BASE}/${LOGNAME}.tar.gz" -C "$TMPDIR_BASE" "$LOGNAME" || {
    techo "Failed to create tar file"
  }

  techo "Logs are archived in ${TMPDIR_BASE}/${LOGNAME}.tar.gz"
}

function cleanup() {
  rm -rf "$TMPDIR" > /dev/null 2>&1
}

# Agent-mode kubeadm uses stylus crictl and spectro-containerd, not host defaults.
function agent-mode-kubeadm-setup() {
  if [ ! -f "${STYLUS_ROOT}/opt/spectrocloud/state/agent-mode" ]; then
    return
  fi

  techo "Detected agent-mode kubeadm host"

  if [ -x "${STYLUS_ROOT}/usr/bin/crictl" ]; then
    CRICTL_BIN="${STYLUS_ROOT}/usr/bin/crictl"
    techo "Using agent-mode crictl binary at ${CRICTL_BIN}"
  fi

  if [ -S "/run/spectro/containerd/containerd.sock" ]; then
    export CONTAINER_RUNTIME_ENDPOINT="unix:///run/spectro/containerd/containerd.sock"
    techo "Using agent-mode containerd socket at ${CONTAINER_RUNTIME_ENDPOINT}"
  fi
}

function sherlock() {
  techo "Detecting k8s distribution"
  if (command -v kubeadm > /dev/null 2>&1); then
    DISTRO="kubeadm"
    agent-mode-kubeadm-setup
     if [ -z "${CRI_CONFIG_FILE}" ] && [ -z "${CONTAINER_RUNTIME_ENDPOINT}" ] \
       && [ ! -f /etc/crictl.yaml ] && [ -S /run/containerd/containerd.sock ]; then
      cat > "${TMPDIR}/crictl.yaml" <<EOF
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
EOF
      export CRI_CONFIG_FILE="${TMPDIR}/crictl.yaml"
    fi
  elif (command -v k3s > /dev/null 2>&1); then
    if k3s crictl ps >/dev/null 2>&1; then
        DISTRO="k3s"
    else
      FOUND+="k3s"
    fi
  elif (command -v rke2 > /dev/null 2>&1); then
    rke2-setup
    if ${RKE2_BIN} >/dev/null 2>&1; then
      DISTRO="rke2"
    else
      FOUND+="rke2"
    fi
  elif [ -d "/var/snap/k8s" ] || \
       systemctl list-units --full -all 2>/dev/null | grep -Fq "k8s.kubelet.service" || \
       systemctl list-units --full -all 2>/dev/null | grep -Fq "snap.k8s.kubelet.service" || \
       (command -v snap >/dev/null 2>&1 && snap list 2>/dev/null | grep -q "^k8s "); then
    canonical-k8s-setup
    DISTRO="canonical"
  else
    techo "Could not detect K8s distribution."
  fi

  if [ -z ${DISTRO} ]; then
    if [ -n "${FOUND}" ]; then
      techo "Could not detect K8s distribution. Found ${FOUND}"
    else
      techo "Could not detect K8s distribution."
    fi
  else
    techo "K8s distribution detected: ${DISTRO}"
  fi
}

function rke2-setup() {
  if RKE2_BIN=$(command -v rke2 2>/dev/null); then
    techo "Using RKE2 binary... ${RKE2_BIN}"
  else
    techo "rke2 command can run, but the binary can't be found"
  fi

  RKE2_DATA_DIR="/var/lib/rancher/rke2" # TODO: input custom-data-dir
  if [ -d "${RKE2_DATA_DIR}" ]; then
    if [ -f "${RKE2_DATA_DIR}/bin/crictl" ]; then
      CRICTL_BIN="${RKE2_DATA_DIR}/bin/crictl"

      if [ -f "${RKE2_DATA_DIR}/agent/etc/crictl.yaml" ]; then
        export CRI_CONFIG_FILE="${RKE2_DATA_DIR}/agent/etc/crictl.yaml"
      fi
  fi

    if [ -f "${RKE2_DATA_DIR}/bin/kubectl" ]; then
      KUBECTL_BIN="${RKE2_DATA_DIR}/bin/kubectl"
    fi
  else
    techo "RKE2 data directory ${RKE2_DATA_DIR} does not exist"
  fi
}

function crictl() {
  if [[ -n "$CRICTL_BIN" && -x "$CRICTL_BIN" ]]; then
    "$CRICTL_BIN" "$@"
  elif command -v crictl >/dev/null 2>&1; then
    command crictl "$@"
  else
    techo "crictl not found and no CRICTL_BIN or CRI_CONFIG_FILE set" >&2
    return 1
  fi
}

function kubectl() {
  # If the proxy was started but has since died, drop back to the real kubeconfig so a lost
  # proxy can't empty the rest of the bundle (kill is a builtin, so no extra process per call).
  if [[ -n "$PROXY_PID" ]] && ! kill -0 "$PROXY_PID" 2>/dev/null; then
    proxy-lost
  fi
  if [[ -n "$KUBECTL_BIN" && -x "$KUBECTL_BIN" ]]; then
    "$KUBECTL_BIN" "$@"
  elif command -v kubectl >/dev/null 2>&1; then
    command kubectl "$@"
  else
    techo "kubectl not found and no KUBECTL_BIN set" >&2
    return 1
  fi
}

# Each kubectl call authenticates and opens a new TLS connection, re-running any exec-plugin every
# time. One `kubectl proxy` authenticates once and holds the connection; the script's calls reach it
# over loopback with a credential-free kubeconfig. Edge usually runs on the node (cert auth to a
# local API server, so little to gain), but some operators run it from outside the node against the
# cluster API, where this helps. Disable with -P. It dispatches through the kubectl() wrapper above,
# so it uses the same resolved binary ($KUBECTL_BIN) the rest of the script does.
USE_PROXY=true
PROXY_PID=""
PROXY_DIR=""
PROXY_BIN=""
REAL_KUBECONFIG=""

function proxy-start() {
  [[ "$USE_PROXY" == true ]] || return 0
  # api-server-gate already proved the API is reachable and (for an exec plugin) cached the
  # credential in the foreground; only start the proxy when cluster collection will happen.
  api-server-usable || return 0
  PROXY_BIN="$KUBECTL_BIN"
  [[ -n "$PROXY_BIN" && -x "$PROXY_BIN" ]] || PROXY_BIN="$(type -P kubectl 2>/dev/null)"
  [[ -n "$PROXY_BIN" ]] || return 0

  PROXY_DIR=$(mktemp -d $MKTEMP_BASEDIR) || { PROXY_DIR=""; return 0; }
  # --port=0 picks a free port and prints it. --reject-paths keeps exec (the MongoDB collection
  # needs it) but rejects attach; --reject-methods drops PUT/PATCH/DELETE. The port is NOT
  # read-only: POST (exec, kubectl auth can-i) is still allowed, and it carries the caller's credentials.
  "$PROXY_BIN" proxy --address=127.0.0.1 --port=0 \
    --reject-paths='^/api/.*/pods/.*/attach' --reject-methods='PUT,PATCH,DELETE' \
    </dev/null >"$PROXY_DIR/proxy.log" 2>&1 &
  PROXY_PID=$!

  local PORT="" LOG="" i
  for ((i = 0; i < 150; i++)); do
    LOG=$(<"$PROXY_DIR/proxy.log")
    if [[ "$LOG" =~ Starting\ to\ serve\ on\ 127\.0\.0\.1:([0-9]+) ]]; then
      PORT="${BASH_REMATCH[1]}"
      break
    fi
    kill -0 "$PROXY_PID" 2>/dev/null || break
    sleep 0.1
  done
  if [[ -z "$PORT" ]]; then
    techo "kubectl proxy did not start; connecting directly. Proxy output: ${LOG}"
    proxy-stop
    return 0
  fi

  # Keep the context's default namespace, for calls that pass an empty -n.
  local CONTEXT_NS
  CONTEXT_NS=$("$PROXY_BIN" config view --minify -o jsonpath='{.contexts[0].context.namespace}' 2>/dev/null)
  cat > "$PROXY_DIR/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: kubectl-proxy
  cluster:
    server: http://127.0.0.1:${PORT}
users:
- name: kubectl-proxy
  user: {}
contexts:
- name: kubectl-proxy
  context:
    cluster: kubectl-proxy
    user: kubectl-proxy
    namespace: ${CONTEXT_NS:-default}
current-context: kubectl-proxy
EOF

  # The proxy gets its credential on the first request; check that works before relying on it.
  if ! KUBECONFIG="$PROXY_DIR/kubeconfig" "$PROXY_BIN" get --raw=/version >/dev/null 2>&1; then
    techo "kubectl proxy is not serving requests; connecting directly. Proxy output: $(<"$PROXY_DIR/proxy.log")"
    proxy-stop
    return 0
  fi

  REAL_KUBECONFIG="$KUBECONFIG"
  export KUBECONFIG="$PROXY_DIR/kubeconfig"
  techo "Using kubectl proxy on 127.0.0.1:${PORT}: one connection and one credential for the whole run (-P to disable)"
}

function proxy-lost() {
  PROXY_PID=""
  export KUBECONFIG="$REAL_KUBECONFIG"
  # May run inside $(...), whose stdout is captured, so record to a file instead of printing.
  [[ -e "$PROXY_DIR/lost" ]] || timestamp > "$PROXY_DIR/lost"
}

function proxy-stop() {
  [[ -n "$PROXY_DIR" ]] || return 0
  if [[ -n "$PROXY_PID" ]]; then
    kill "$PROXY_PID" 2>/dev/null
    wait "$PROXY_PID" 2>/dev/null
    PROXY_PID=""
  fi
  if [[ -e "$PROXY_DIR/lost" ]]; then
    techo "kubectl proxy exited during the run (noticed $(<"$PROXY_DIR/lost")); later calls connected directly"
  fi
  if [[ -n "$TMPDIR" && -d "$TMPDIR" && -n "$REAL_KUBECONFIG" ]]; then
    techo "Collected through kubectl proxy (its output: kubectl-proxy.log)"
    cp "$PROXY_DIR/proxy.log" "$TMPDIR/kubectl-proxy.log" 2>/dev/null
  fi
  [[ -n "$REAL_KUBECONFIG" ]] && export KUBECONFIG="$REAL_KUBECONFIG"
  rm -rf "$PROXY_DIR"
  PROXY_DIR=""
}

function var-log() {
  techo "Collecting logs from /var/log"
  mkdir -p $TMPDIR/var/log
  for logfile in /var/log/*log*; do
    if file "$logfile" | grep -q "text"; then
      cp -p "$logfile" "$TMPDIR/var/log" 2>&1
    fi
  done

  # Collect SpectroCloud logs written by system tasks (e.g. cert renewal)
  if [ -d /var/log/spectrocloud ]; then
    techo "Collecting logs from /var/log/spectrocloud"
    mkdir -p "$TMPDIR/var/log/spectrocloud"
    ls -lah /var/log/spectrocloud/ > "$TMPDIR/var/log/spectrocloud/files" 2>&1
    for logfile in /var/log/spectrocloud/*; do
      if [ -f "$logfile" ] && file "$logfile" | grep -q "text"; then
        cp -p "$logfile" "$TMPDIR/var/log/spectrocloud" 2>&1
      fi
    done
  fi
}

function journald-log() {
  techo "Collecting logs from journald using flags ${JOURNALD_FLAGS}"
  mkdir -p $TMPDIR/journald

  journalctl --no-pager -k $JOURNALD_FLAGS >"$TMPDIR/journald/dmesg"
  journalctl --no-pager --list-boot $JOURNALD_FLAGS >"$TMPDIR/journald/journal-boot"

  # Previous boot's kernel log — critical for post-crash forensics (GPU wedges,
  # PCIe faults, kernel panics that force a reboot). Only present when
  # journald has persistent storage enabled (Storage=persistent, /var/log/journal
  # populated). Empty file on volatile systems is normal.
  if [ -d /var/log/journal ] && journalctl --list-boots --no-pager 2>/dev/null | awk '{print $1}' | grep -q '^-1$'; then
    techo "Collecting kernel log from previous boot (post-crash forensics)"
    journalctl --no-pager -b -1 -k >"$TMPDIR/journald/dmesg-previous-boot" 2>&1
    journalctl --no-pager -b -1 >"$TMPDIR/journald/journalctl-previous-boot" 2>&1
  fi

  for JOURNALD_LOG in "${JOURNALD_LOGS[@]}"; do
    if systemctl list-units --full -all | grep -Fq "$JOURNALD_LOG.service"; then
      techo "Collecting logs for $JOURNALD_LOG"
      journalctl --no-pager -u "$JOURNALD_LOG" $JOURNALD_FLAGS >"$TMPDIR/journald/$JOURNALD_LOG.log"
    fi
  done

  journalctl --no-pager $JOURNALD_FLAGS >"$TMPDIR/journald/journalctl"
}

function storage-info() {
  # Collect host storage state — block devices, filesystems, LVM, NVMe.
  # Palette edge hosts run on LVM (spectro-data-vg / spectro-data-lv) with
  # the persistent partition at /opt; AI appliances additionally park model
  # weights under /opt/data/spectrocloud/models/ (hundreds of GB), so LVM
  # health and NVMe state are load-bearing for troubleshooting.
  techo "Collecting storage info"
  mkdir -p "$TMPDIR/storage"

  # Block devices + filesystems
  if command -v lsblk >/dev/null 2>&1; then
    lsblk -f > "$TMPDIR/storage/lsblk-f.txt" 2>&1
    lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS,FSTYPE,LABEL,UUID,MODEL,SERIAL,TRAN,ROTA,STATE > "$TMPDIR/storage/lsblk-detail.txt" 2>&1
  fi

  # Filesystem usage
  df -h > "$TMPDIR/storage/df-h.txt" 2>&1
  df -i > "$TMPDIR/storage/df-i.txt" 2>&1

  # Mount state
  cat /proc/mounts > "$TMPDIR/storage/proc-mounts" 2>&1
  [ -f /etc/fstab ] && cp -p /etc/fstab "$TMPDIR/storage/etc-fstab" 2>&1

  # Partition tables
  if command -v fdisk >/dev/null 2>&1; then
    fdisk -l > "$TMPDIR/storage/fdisk-l.txt" 2>&1
  fi

  # LVM (Palette persistent partition is LVM-backed by default)
  if command -v pvdisplay >/dev/null 2>&1; then
    pvdisplay > "$TMPDIR/storage/pvdisplay.txt" 2>&1
    vgdisplay > "$TMPDIR/storage/vgdisplay.txt" 2>&1
    lvdisplay > "$TMPDIR/storage/lvdisplay.txt" 2>&1
    pvs > "$TMPDIR/storage/pvs.txt" 2>&1
    vgs > "$TMPDIR/storage/vgs.txt" 2>&1
    lvs > "$TMPDIR/storage/lvs.txt" 2>&1
  fi

  # NVMe inventory + SMART health (per-drive). timeout guards against a
  # wedged controller returning slowly or hanging.
  if command -v nvme >/dev/null 2>&1; then
    timeout 15 nvme list > "$TMPDIR/storage/nvme-list.txt" 2>&1 || echo "(nvme list timed out or failed)" >> "$TMPDIR/storage/nvme-list.txt"
    for dev in /dev/nvme[0-9]*n[0-9]*; do
      [ -b "$dev" ] || continue
      name=$(basename "$dev")
      timeout 10 nvme id-ctrl "$dev" > "$TMPDIR/storage/nvme-idctrl-${name}.txt" 2>&1 || true
      timeout 10 nvme smart-log "$dev" > "$TMPDIR/storage/nvme-smart-${name}.txt" 2>&1 || true
    done
  fi
  if command -v smartctl >/dev/null 2>&1; then
    for dev in /dev/nvme[0-9]*n[0-9]* /dev/sd? /dev/nvme[0-9]*; do
      [ -b "$dev" ] || continue
      name=$(basename "$dev")
      # smartctl on a failing drive can wait tens of seconds per query.
      timeout 20 smartctl -a "$dev" > "$TMPDIR/storage/smartctl-${name}.txt" 2>&1 || true
    done
  fi

  # sysfs block device attributes — mirrors what stylus/pkg/disk reads for
  # disk enumeration (dm UUIDs for LVM/dm-crypt/multipath, rotational flag
  # for SSD vs HDD, hidden flag, raw size). All read-only sysfs paths.
  if [ -d /sys/block ]; then
    {
      for d in /sys/block/*; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        printf "=== %s ===\n" "$name"
        for attr in size hidden removable ro queue/rotational queue/scheduler dm/name dm/uuid device/model device/vendor device/serial; do
          [ -r "$d/$attr" ] && printf "  %-24s = %s\n" "$attr" "$(cat "$d/$attr" 2>/dev/null)"
        done
      done
    } > "$TMPDIR/storage/sysfs-block-attributes.txt" 2>&1
  fi

  # /dev/disk/by-* symlink inventory — canonical for UUID / PARTUUID / LABEL /
  # PATH / ID lookups. Read-only listing.
  if [ -d /dev/disk ]; then
    ls -laR /dev/disk > "$TMPDIR/storage/dev-disk-tree.txt" 2>&1
  fi

  # Device-mapper tree — LVM, multipath, dm-crypt topology. Read-only.
  if command -v dmsetup >/dev/null 2>&1; then
    dmsetup ls --tree > "$TMPDIR/storage/dmsetup-tree.txt" 2>&1
    dmsetup info > "$TMPDIR/storage/dmsetup-info.txt" 2>&1
  fi

  # NVMe native-multipath subsystem enumeration (stylus/pkg/disk treats
  # /sys/devices/virtual/nvme-subsystem/* as real disks — worth capturing).
  if [ -d /sys/class/nvme-subsystem ]; then
    ls -laR /sys/class/nvme-subsystem > "$TMPDIR/storage/nvme-subsystem-tree.txt" 2>&1
  fi
}

function gpu-info() {
  # Collect GPU host state for AI/inference appliances (launchpad-ai and other
  # GPU-bearing edge nodes). Emits an empty gpu/ directory on nodes with no
  # GPU — safe on non-GPU hosts.
  techo "Collecting GPU info (AMD + NVIDIA)"
  mkdir -p "$TMPDIR/gpu"

  # PCI enumeration — always available, tells us what GPUs are present even
  # when vendor tooling isn't installed on the host.
  if command -v lspci >/dev/null 2>&1; then
    lspci -nn 2>/dev/null | grep -iE "vga|3d|display|nvidia|amd/ati|amd inst|advanced micro" > "$TMPDIR/gpu/lspci-gpu.txt" 2>&1
    lspci -tv > "$TMPDIR/gpu/lspci-tree.txt" 2>&1
  fi

  # --- AMD (amdgpu, ROCm) ---
  # Kairos/Palette edge hosts are minimal and typically do NOT have rocm-smi
  # on the host — the tool ships inside GPU-workload containers. We prefer
  # sysfs (always available) and fall back to running rocm-smi via kubectl
  # exec if the amdgpu operator's device-plugin pod exists.
  if [ -d /sys/module/amdgpu ]; then
    techo "Collecting AMD GPU info"
    mkdir -p "$TMPDIR/gpu/amd"

    # Driver version
    cat /sys/module/amdgpu/version > "$TMPDIR/gpu/amd/amdgpu-module-version" 2>&1
    modinfo amdgpu > "$TMPDIR/gpu/amd/amdgpu-modinfo" 2>&1

    # Module parameters (lockup_timeout, reset_method, gpu_recovery, etc.)
    for p in /sys/module/amdgpu/parameters/*; do
      [ -r "$p" ] && printf "%s = %s\n" "$(basename "$p")" "$(cat "$p" 2>/dev/null)"
    done > "$TMPDIR/gpu/amd/amdgpu-parameters" 2>&1

    # Kernel messages matching amdgpu / drm / pcieport — the primary signal
    # for GPU driver panics, DRM subsystem faults, and PCIe link-training or
    # AER errors that userspace tools (rocm-smi/amd-smi) won't surface.
    if command -v dmesg >/dev/null 2>&1; then
      dmesg -T 2>/dev/null | grep -iE "amdgpu|drm|pcieport" > "$TMPDIR/gpu/amd/amdgpu-dmesg.log" 2>&1 || \
        dmesg | grep -iE "amdgpu|drm|pcieport" > "$TMPDIR/gpu/amd/amdgpu-dmesg.log" 2>&1 || true
    fi

    # Per-card VBIOS + firmware component versions from sysfs
    for pcidir in /sys/bus/pci/devices/*/vbios_version; do
      [ -f "$pcidir" ] || continue
      pci=$(basename "$(dirname "$pcidir")")
      printf "%s  VBIOS=%s\n" "$pci" "$(cat "$pcidir")" >> "$TMPDIR/gpu/amd/amdgpu-vbios-versions"
    done 2>/dev/null
    for fwdir in /sys/bus/pci/devices/*/fw_version; do
      [ -d "$fwdir" ] || continue
      pci=$(basename "$(dirname "$fwdir")")
      {
        echo "=== $pci ==="
        for f in "$fwdir"/*; do
          [ -r "$f" ] && printf "  %-20s = %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
        done
      } >> "$TMPDIR/gpu/amd/amdgpu-firmware-versions"
    done 2>/dev/null

    # RAS state per card (bad-page counts, ECC counters)
    for rasdir in /sys/bus/pci/devices/*/ras; do
      [ -d "$rasdir" ] || continue
      pci=$(basename "$(dirname "$rasdir")")
      {
        echo "=== $pci ==="
        for f in "$rasdir"/*_err_count "$rasdir"/features "$rasdir"/gpu_vram_bad_pages_count; do
          [ -r "$f" ] && printf "  %-30s = %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
        done
      } >> "$TMPDIR/gpu/amd/amdgpu-ras-state"
    done 2>/dev/null

    # Per-card temperature/utilization from hwmon
    for hwmondir in /sys/bus/pci/devices/*/hwmon/hwmon*; do
      [ -d "$hwmondir" ] || continue
      pci=$(basename "$(dirname "$(dirname "$hwmondir")")")
      {
        echo "=== $pci ==="
        for f in "$hwmondir"/temp*_input "$hwmondir"/temp*_label \
                 "$hwmondir"/power*_average "$hwmondir"/power*_cap \
                 "$hwmondir"/in*_input "$hwmondir"/fan*_input; do
          [ -r "$f" ] && printf "  %-20s = %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
        done
      } >> "$TMPDIR/gpu/amd/amdgpu-hwmon"
    done 2>/dev/null

    # rocm-smi / amd-smi output (prefer host binary; fall back to any AMD GPU
    # operator or workload pod). ROCm installs its tooling into a versioned
    # directory like /opt/rocm-7.2.1/bin/ that is NOT on the default PATH, so
    # `command -v rocm-smi` / `which amd-smi` can miss binaries that clearly
    # exist. We discover them via a globbed lookup and invoke by absolute path.
    # amd-smi is the newer replacement for rocm-smi and is preferred when both
    # exist; we still capture rocm-smi output where available.
    find-rocm-tool() {
      # Usage: find-rocm-tool <tool-name>
      # Echoes the first existing absolute path for the tool, or nothing.
      # Search order: PATH, well-known ROCm install dirs, then a `find` sweep
      # of /opt (ROCm ships under /opt/rocm-<version>/, which is NOT on the
      # default PATH, so `which` misses it). We deliberately skip container
      # rootfs paths (/run/containerd/.../rootfs, /opt/containerd/snapshots)
      # here — those binaries need their container's mount namespace to run;
      # they should be invoked via `kubectl exec` instead.
      local tool="$1" p
      if command -v "$tool" >/dev/null 2>&1; then
        command -v "$tool"
        return 0
      fi
      for p in /opt/rocm/bin/"$tool" /opt/rocm-*/bin/"$tool" /usr/local/bin/"$tool" /usr/bin/"$tool"; do
        [ -x "$p" ] && { echo "$p"; return 0; }
      done
      if command -v find >/dev/null 2>&1; then
        p=$(timeout 15 find /opt -maxdepth 4 -type f -name "$tool" -executable \
              -not -path '/opt/containerd/*' 2>/dev/null | head -1)
        [ -n "$p" ] && { echo "$p"; return 0; }
      fi
      return 1
    }

    find-rocm-tool-in-pod() {
      # Usage: find-rocm-tool-in-pod <ns> <pod> <tool>
      # Echoes the first existing absolute path for the tool inside the pod.
      # Falls back to `find /opt /usr` — ROCm ships tools under versioned
      # /opt/rocm-<ver>/bin/ that aren't on PATH inside the container either.
      local ns="$1" pod="$2" tool="$3"
      timeout 20 kubectl -n "$ns" exec "$pod" -- sh -c "
        command -v $tool 2>/dev/null && exit 0
        for p in /opt/rocm/bin/$tool /opt/rocm-*/bin/$tool /usr/local/bin/$tool /usr/bin/$tool; do
          [ -x \"\$p\" ] && { echo \"\$p\"; exit 0; }
        done
        p=\$(find /opt /usr -maxdepth 5 -type f -name $tool -executable 2>/dev/null | head -1)
        [ -n \"\$p\" ] && { echo \"\$p\"; exit 0; }
        exit 1
      " 2>/dev/null
    }

    ROCM_SMI_BIN="$(find-rocm-tool rocm-smi)"
    AMD_SMI_BIN="$(find-rocm-tool amd-smi)"

    if [ -n "$ROCM_SMI_BIN" ]; then
      techo "Running rocm-smi on host: $ROCM_SMI_BIN"
      timeout 30 "$ROCM_SMI_BIN" -a > "$TMPDIR/gpu/amd/rocm-smi-all.txt" 2>&1 || true
      timeout 30 "$ROCM_SMI_BIN" --showhw --showdriverversion --showvbios --showtemp --showuse --showpower --showfw --showbios > "$TMPDIR/gpu/amd/rocm-smi-detail.txt" 2>&1 || true
    fi
    if [ -n "$AMD_SMI_BIN" ]; then
      techo "Running amd-smi on host: $AMD_SMI_BIN"
      timeout 30 "$AMD_SMI_BIN" version > "$TMPDIR/gpu/amd/amd-smi-version.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" list > "$TMPDIR/gpu/amd/amd-smi-list.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" static > "$TMPDIR/gpu/amd/amd-smi-static.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" metric > "$TMPDIR/gpu/amd/amd-smi-metric.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" firmware > "$TMPDIR/gpu/amd/amd-smi-firmware.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" bad-pages > "$TMPDIR/gpu/amd/amd-smi-bad-pages.txt" 2>&1 || true
      timeout 30 "$AMD_SMI_BIN" topology > "$TMPDIR/gpu/amd/amd-smi-topology.txt" 2>&1 || true
    fi

    # If neither is on the host, try inside any candidate pod.
    if [ -z "$ROCM_SMI_BIN" ] && [ -z "$AMD_SMI_BIN" ] && api-server-usable; then
      # rocm-smi / amd-smi live inside GPU-workload containers, not on Kairos
      # hosts. Try any pod in amd-gpu-operator, then any running vLLM/engine
      # pod in launchpad-ai. All kubectl exec calls are timeout-guarded.
      for NS in amd-gpu-operator launchpad-ai; do
        for CAND in $(timeout 10 kubectl -n "$NS" get pods --field-selector=status.phase=Running -o name 2>/dev/null); do
          POD_ROCM_SMI="$(find-rocm-tool-in-pod "$NS" "$CAND" rocm-smi)"
          POD_AMD_SMI="$(find-rocm-tool-in-pod "$NS" "$CAND" amd-smi)"
          if [ -n "$POD_ROCM_SMI" ] || [ -n "$POD_AMD_SMI" ]; then
            if [ -n "$POD_ROCM_SMI" ]; then
              techo "Collecting rocm-smi via $NS/$CAND ($POD_ROCM_SMI)"
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_ROCM_SMI" -a > "$TMPDIR/gpu/amd/rocm-smi-all.txt" 2>&1 || echo "(rocm-smi -a via kubectl timed out or failed)" >> "$TMPDIR/gpu/amd/rocm-smi-all.txt"
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_ROCM_SMI" --showhw --showdriverversion --showvbios --showtemp --showuse --showpower --showfw --showbios > "$TMPDIR/gpu/amd/rocm-smi-detail.txt" 2>&1 || echo "(rocm-smi --show* via kubectl timed out or failed)" >> "$TMPDIR/gpu/amd/rocm-smi-detail.txt"
            fi
            if [ -n "$POD_AMD_SMI" ]; then
              techo "Collecting amd-smi via $NS/$CAND ($POD_AMD_SMI)"
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" version > "$TMPDIR/gpu/amd/amd-smi-version.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" list > "$TMPDIR/gpu/amd/amd-smi-list.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" static > "$TMPDIR/gpu/amd/amd-smi-static.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" metric > "$TMPDIR/gpu/amd/amd-smi-metric.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" firmware > "$TMPDIR/gpu/amd/amd-smi-firmware.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" bad-pages > "$TMPDIR/gpu/amd/amd-smi-bad-pages.txt" 2>&1 || true
              timeout 30 kubectl -n "$NS" exec "$CAND" -- "$POD_AMD_SMI" topology > "$TMPDIR/gpu/amd/amd-smi-topology.txt" 2>&1 || true
            fi
            break 2
          fi
        done
      done
    fi

    if [ -z "$ROCM_SMI_BIN" ] && [ -z "$AMD_SMI_BIN" ] && [ ! -s "$TMPDIR/gpu/amd/rocm-smi-all.txt" ] && [ ! -s "$TMPDIR/gpu/amd/amd-smi-list.txt" ]; then
      echo "rocm-smi / amd-smi not found on host or in any candidate pod (amd-gpu-operator/launchpad-ai). Searched: PATH, /opt/rocm/bin, /opt/rocm-*/bin, /usr/local/bin, /usr/bin." > "$TMPDIR/gpu/amd/rocm-smi-status"
    fi

    # devcoredumps (preserved by /oem udev rule — see launchpad-ai PRs #512, #530)
    if [ -d /var/log/amdgpu-devcoredump ]; then
      techo "Collecting AMD GPU devcoredumps"
      mkdir -p "$TMPDIR/gpu/amd/devcoredump"
      cp -p /var/log/amdgpu-devcoredump/*.bin "$TMPDIR/gpu/amd/devcoredump/" 2>/dev/null || true
      ls -la /var/log/amdgpu-devcoredump/ > "$TMPDIR/gpu/amd/devcoredump/listing" 2>&1
    fi

    # Any live devcoredumps still sitting in /sys (not yet freed by kernel)
    if [ -d /sys/class/devcoredump ]; then
      ls -la /sys/class/devcoredump/ > "$TMPDIR/gpu/amd/sys-devcoredump-listing" 2>&1
    fi
  fi

  # --- NVIDIA (nvidia driver) ---
  if [ -e /proc/driver/nvidia ] || command -v nvidia-smi >/dev/null 2>&1; then
    techo "Collecting NVIDIA GPU info"
    mkdir -p "$TMPDIR/gpu/nvidia"

    if [ -e /proc/driver/nvidia/version ]; then
      cat /proc/driver/nvidia/version > "$TMPDIR/gpu/nvidia/driver-version" 2>&1
    fi

    if command -v nvidia-smi >/dev/null 2>&1; then
      timeout 20 nvidia-smi -q > "$TMPDIR/gpu/nvidia/nvidia-smi-query.txt" 2>&1 || echo "(nvidia-smi -q timed out or failed)" >> "$TMPDIR/gpu/nvidia/nvidia-smi-query.txt"
      timeout 10 nvidia-smi > "$TMPDIR/gpu/nvidia/nvidia-smi.txt" 2>&1 || true
      timeout 15 nvidia-smi topo -m > "$TMPDIR/gpu/nvidia/nvidia-smi-topo.txt" 2>&1 || true
      timeout 15 nvidia-smi --query-gpu=index,name,pci.bus_id,vbios_version,driver_version,pstate,temperature.gpu,utilization.gpu,utilization.memory,memory.total,memory.used,ecc.errors.corrected.aggregate.total,ecc.errors.uncorrected.aggregate.total --format=csv > "$TMPDIR/gpu/nvidia/nvidia-smi-summary.csv" 2>&1 || true
    elif api-server-usable; then
      # Try NVIDIA GPU operator's driver/validator pod, then any running vLLM
      for NS in gpu-operator launchpad-ai; do
        for CAND in $(timeout 10 kubectl -n "$NS" get pods --field-selector=status.phase=Running -o name 2>/dev/null); do
          if timeout 10 kubectl -n "$NS" exec "$CAND" -- which nvidia-smi >/dev/null 2>&1; then
            techo "Collecting nvidia-smi via $NS/$CAND"
            timeout 30 kubectl -n "$NS" exec "$CAND" -- nvidia-smi -q > "$TMPDIR/gpu/nvidia/nvidia-smi-query.txt" 2>&1 || true
            timeout 20 kubectl -n "$NS" exec "$CAND" -- nvidia-smi topo -m > "$TMPDIR/gpu/nvidia/nvidia-smi-topo.txt" 2>&1 || true
            break 2
          fi
        done
      done
    fi

    # nvidia-bug-report.sh — NVIDIA driver's built-in diagnostic collector.
    # Ships in the nvidia-utils/driver package. On Palette NVIDIA appliances
    # the driver + userspace tools live inside the GPU Operator's driver
    # DaemonSet container, NOT on the host (Kairos is minimal). So: try the
    # host binary first, then fall back to kubectl exec into any pod in
    # gpu-operator or launchpad-ai that has the tool.
    # Read-only from a system perspective (only writes to its output file);
    # hard 180s cap because it can hang on a wedged GPU.
    NVIDIA_BUG_REPORT_CAPTURED=0
    if command -v nvidia-bug-report.sh >/dev/null 2>&1; then
      techo "Running nvidia-bug-report.sh on host (bounded at 180s)"
      if timeout 180 sh -c "cd '$TMPDIR/gpu/nvidia' && nvidia-bug-report.sh --output-file nvidia-bug-report.log.gz" >/dev/null 2>&1; then
        NVIDIA_BUG_REPORT_CAPTURED=1
      fi
    fi
    if [ "$NVIDIA_BUG_REPORT_CAPTURED" = "0" ] && api-server-usable; then
      # Fallback: exec inside any driver / validator / vLLM pod that ships
      # the tool. Stream the .gz back over stdout so we don't need kubectl cp
      # or an in-pod cleanup step.
      for NS in gpu-operator launchpad-ai; do
        for CAND in $(timeout 10 kubectl -n "$NS" get pods --field-selector=status.phase=Running -o name 2>/dev/null); do
          if timeout 10 kubectl -n "$NS" exec "$CAND" -- sh -c 'command -v nvidia-bug-report.sh' >/dev/null 2>&1; then
            techo "Running nvidia-bug-report.sh via $NS/$CAND (bounded at 180s)"
            if timeout 180 kubectl -n "$NS" exec "$CAND" -- sh -c 'nvidia-bug-report.sh --output-file /tmp/nvidia-bug-report-sb.log.gz >/dev/null 2>&1 && cat /tmp/nvidia-bug-report-sb.log.gz && rm -f /tmp/nvidia-bug-report-sb.log.gz' > "$TMPDIR/gpu/nvidia/nvidia-bug-report.log.gz" 2>/dev/null; then
              # Sanity check: empty file = something went wrong
              if [ -s "$TMPDIR/gpu/nvidia/nvidia-bug-report.log.gz" ]; then
                NVIDIA_BUG_REPORT_CAPTURED=1
                break 2
              fi
            fi
          fi
        done
      done
    fi
    if [ "$NVIDIA_BUG_REPORT_CAPTURED" = "0" ]; then
      echo "nvidia-bug-report.sh not found on host or in any candidate pod (gpu-operator/launchpad-ai). Check nvidia-smi output in this dir instead." > "$TMPDIR/gpu/nvidia/nvidia-bug-report-status"
    fi

    if [ -d /var/log/nvidia-devcoredump ]; then
      techo "Collecting NVIDIA GPU devcoredumps"
      mkdir -p "$TMPDIR/gpu/nvidia/devcoredump"
      cp -p /var/log/nvidia-devcoredump/*.bin "$TMPDIR/gpu/nvidia/devcoredump/" 2>/dev/null || true
      ls -la /var/log/nvidia-devcoredump/ > "$TMPDIR/gpu/nvidia/devcoredump/listing" 2>&1
    fi
  fi

  # --- launchpad-ai on-disk state ---
  # Local models directory shape (do NOT copy weights — potentially hundreds of GB)
  if [ -d /opt/data/spectrocloud/models ]; then
    techo "Collecting launchpad-ai local models directory shape"
    mkdir -p "$TMPDIR/gpu/launchpad-ai"
    ls -la /opt/data/spectrocloud/models/ > "$TMPDIR/gpu/launchpad-ai/models-dir-listing" 2>&1
    # metadata.yaml files are small (~20KB each) and describe every published
    # variant + recipe — critical context for troubleshooting engine crashes.
    find /opt/data/spectrocloud/models -maxdepth 3 -name metadata.yaml -type f 2>/dev/null | while read -r f; do
      relpath=${f#/opt/data/spectrocloud/models/}
      dest="$TMPDIR/gpu/launchpad-ai/models-metadata/$(dirname "$relpath")"
      mkdir -p "$dest"
      cp -p "$f" "$dest/" 2>/dev/null || true
    done
  fi
}

function system-info() {
  techo "Collecting system info"
  mkdir -p $TMPDIR/systeminfo

  if command -v hostname 2>&1 >/dev/null; then
    hostname > $TMPDIR/systeminfo/hostname 2>&1
    hostname -f > $TMPDIR/systeminfo/hostnamefqdn 2>&1
  fi

  cat /proc/cmdline > $TMPDIR/systeminfo/cmdline 2>&1
  cat /etc/*release > $TMPDIR/systeminfo/osrelease 2>&1

  cp -p /etc/hosts $TMPDIR/systeminfo/etchosts 2>&1
  cp -p /etc/resolv.conf $TMPDIR/systeminfo/etcresolvconf 2>&1
}

function chronyd-info() {
  techo "Collecting chronyd time synchronization info"
  mkdir -p $TMPDIR/chronyd

  # Check if chronyc command exists
  if ! command -v chronyc >/dev/null 2>&1; then
    techo "chronyc command not found, skipping chronyd collection"
    echo "chronyc command not found" > $TMPDIR/chronyd/not-installed 2>&1
    return
  fi

  # Collect current system time and date information
  date > $TMPDIR/chronyd/system-date 2>&1
  timedatectl status > $TMPDIR/chronyd/timedatectl-status 2>&1 || techo "timedatectl not available"

  # Collect chronyd tracking status (shows current time sync state)
  chronyc tracking > $TMPDIR/chronyd/tracking 2>&1

  # Collect NTP sources (shows all NTP servers being used)
  chronyc sources -v > $TMPDIR/chronyd/sources-verbose 2>&1

  # Collect source statistics
  chronyc sourcestats -v > $TMPDIR/chronyd/sourcestats-verbose 2>&1

  # Collect chronyd activity status
  chronyc activity > $TMPDIR/chronyd/activity 2>&1

  # Collect NTP server statistics (if server mode is enabled)
  chronyc serverstats > $TMPDIR/chronyd/serverstats 2>&1

  # Collect chronyd version
  chronyc -v > $TMPDIR/chronyd/version 2>&1

  # Collect chronyd service status
  systemctl status chronyd > $TMPDIR/chronyd/service-status 2>&1 || techo "chronyd service not found in systemctl"

  # Check if chronyd is enabled
  systemctl is-enabled chronyd > $TMPDIR/chronyd/service-enabled 2>&1 || techo "chronyd service not enabled"

  # Collect chronyd configuration files
  if [ -f /etc/chrony.conf ]; then
    cp -p /etc/chrony.conf $TMPDIR/chronyd/chrony.conf 2>&1
    techo "Collected /etc/chrony.conf"
  fi

  if [ -f /etc/chrony/chrony.conf ]; then
    cp -p /etc/chrony/chrony.conf $TMPDIR/chronyd/chrony.conf 2>&1
    techo "Collected /etc/chrony/chrony.conf"
  fi

  # Collect chrony.d configuration directory if it exists
  if [ -d /etc/chrony.d ]; then
    mkdir -p $TMPDIR/chronyd/chrony.d
    ls -lah /etc/chrony.d/ > $TMPDIR/chronyd/chrony.d/files 2>&1
    cp -p /etc/chrony.d/* $TMPDIR/chronyd/chrony.d/ 2>&1
    techo "Collected /etc/chrony.d/ configuration files"
  fi

  # Collect chrony drift file if it exists
  if [ -f /var/lib/chrony/drift ]; then
    cp -p /var/lib/chrony/drift $TMPDIR/chronyd/drift 2>&1
    techo "Collected chronyd drift file"
  fi

  techo "Chronyd information collection complete"
}

function stylus-files() {
  techo "Collecting /oem files"
  mkdir -p $TMPDIR/oem
  ls -lah /oem/ > $TMPDIR/oem/files 2>&1
  cp -prf /oem/. $TMPDIR/oem 2>&1

  techo "Collecting /run/stylus files"
  mkdir -p $TMPDIR/run/stylus
  ls -lah /run/stylus/ > $TMPDIR/run/stylus/files 2>&1
  cp -prf /run/stylus/* $TMPDIR/run/stylus 2>&1

  techo "Collecting /usr/local/cloud-config files"
  mkdir -p $TMPDIR/usr/local/cloud-config
  ls -lah /usr/local/cloud-config/ > $TMPDIR/usr/local/cloud-config/files 2>&1
  cp -prf /usr/local/cloud-config/* $TMPDIR/usr/local/cloud-config 2>&1

  techo "Collecting /run/immucore files"
  mkdir -p $TMPDIR/run/immucore
  ls -lah /run/immucore/ > $TMPDIR/run/immucore/files 2>&1
  cp -prf /run/immucore/* $TMPDIR/run/immucore 2>&1

  # collect bundle-pkg index.json if exists
  techo "Collecting bundle-pkg index.json if exists"
  if [ -f "/usr/local/spectrocloud/bundle/bundle-pkg/index.json" ]; then
    mkdir -p $TMPDIR/usr/local/spectrocloud/bundle/bundle-pkg
    cp -p "/usr/local/spectrocloud/bundle/bundle-pkg/index.json" "$TMPDIR/usr/local/spectrocloud/bundle/bundle-pkg/" 2>&1
    techo "Collected bundle-pkg index.json"
  else
    techo "bundle-pkg index.json not found at /usr/local/spectrocloud/bundle/bundle-pkg/index.json"
  fi

  # collect installer.log if exists
  techo "Collecting installer.log if exists"
  if [ -f "/usr/local/installer.log" ]; then
    mkdir -p $TMPDIR/usr/local
    cp -p "/usr/local/installer.log" "$TMPDIR/usr/local/" 2>&1
    techo "Collected installer.log"
  else
    techo "installer.log not found at /usr/local/installer.log"
  fi

  # collect stylus-content-script.log if exists
  techo "Collecting stylus-content-script.log if exists"
  if [ -f "/usr/local/spectrocloud/stylus-content-script.log" ]; then
    mkdir -p $TMPDIR/usr/local/spectrocloud
    cp -p "/usr/local/spectrocloud/stylus-content-script.log" "$TMPDIR/usr/local/spectrocloud/" 2>&1
    techo "Collected stylus-content-script.log"
  else
    techo "stylus-content-script.log not found at /usr/local/spectrocloud/stylus-content-script.log"
  fi

  # collect containerd config.toml if exists
  techo "Collecting containerd config.toml if exists"
  if [ -f "/etc/containerd/config.toml" ]; then
    mkdir -p $TMPDIR/etc/containerd
    cp -p "/etc/containerd/config.toml" "$TMPDIR/etc/containerd/" 2>&1
    techo "Collected containerd config.toml"
  else
    techo "containerd config.toml not found at /etc/containerd/config.toml"
  fi

  # collect containerd conf.d/*.toml files if they exist
  techo "Collecting containerd conf.d/*.toml files if they exist"
  if [ -d "/etc/containerd/conf.d" ]; then
    mkdir -p $TMPDIR/etc/containerd/conf.d
    ls -lah /etc/containerd/conf.d/ > "$TMPDIR/etc/containerd/conf.d/files" 2>&1
    
    # collect all .toml files from conf.d directory
    for file in /etc/containerd/conf.d/*.toml; do
      if [ -f "$file" ]; then
        cp -p "$file" "$TMPDIR/etc/containerd/conf.d/" 2>&1
        techo "Collected containerd config file: $(basename $file)"
      fi
    done
    
    # check if any .toml files were found
    if [ -z "$(ls -A $TMPDIR/etc/containerd/conf.d/*.toml 2>/dev/null)" ]; then
      techo "No .toml files found in /etc/containerd/conf.d/"
    fi
  else
    techo "containerd conf.d directory not found at /etc/containerd/conf.d"
  fi

  # collect bundle directory listing
  techo "Collecting bundle directory listing"
  if [ -d "/usr/local/spectrocloud/bundle" ]; then
    mkdir -p $TMPDIR/usr/local/spectrocloud/bundle
    ls -larthR /usr/local/spectrocloud/bundle/ > "$TMPDIR/usr/local/spectrocloud/bundle/directory-listing.txt" 2>&1
    techo "Collected bundle directory listing"
  else
    techo "bundle directory not found at /usr/local/spectrocloud/bundle"
  fi

# collect content from /opt/spectrocloud/bin-checksums/*
  techo "Collecting content from /opt/spectrocloud/bin-checksums/*"
  mkdir -p $TMPDIR/opt/spectrocloud/bin-checksums
  for file in /opt/spectrocloud/bin-checksums/*; do
    if [ -f "$file" ]; then
      cp -p "$file" "$TMPDIR/opt/spectrocloud/bin-checksums" 2>&1
    fi
  done

  #  check if sha256sum is installed, fallback to openssl
  if command -v sha256sum >/dev/null 2>&1; then
    CHECKSUM_CMD="sha256sum"
  elif command -v openssl >/dev/null 2>&1; then
    CHECKSUM_CMD="openssl dgst -sha256"
  else
    techo "Neither sha256sum nor openssl commands found"
    return
  fi

  # collect checksums for /opt/spectrocloud/bin/*
  techo "Collecting checksums for /opt/spectrocloud/bin/* using $CHECKSUM_CMD"
  mkdir -p $TMPDIR/opt/spectrocloud/bin
  for file in /opt/spectrocloud/bin/*; do
    if [ -f "$file" ]; then
      $CHECKSUM_CMD "$file" > "$TMPDIR/opt/spectrocloud/bin/$(basename $file).sha256" 2>&1
    fi
  done
}

function canonical-k8s-files() {
  techo "Collecting Canonical k8s snap files"
  CK8S_CURRENT_DIR="/var/snap/k8s/current"
  CK8S_COMMON_DIR="/var/snap/k8s/common"

  mkdir -p $TMPDIR/canonical-k8s

  if [ -d "${CK8S_CURRENT_DIR}/args" ]; then
    mkdir -p $TMPDIR/canonical-k8s/args
    ls -lah "${CK8S_CURRENT_DIR}/args" > $TMPDIR/canonical-k8s/args/files 2>&1
    cp -prf "${CK8S_CURRENT_DIR}/args"/* $TMPDIR/canonical-k8s/args 2>&1
  fi

  if [ -d "${CK8S_CURRENT_DIR}/certs" ]; then
    mkdir -p $TMPDIR/canonical-k8s/certs
    ls -lah "${CK8S_CURRENT_DIR}/certs" > $TMPDIR/canonical-k8s/certs/files 2>&1
    cp -prf "${CK8S_CURRENT_DIR}/certs"/* $TMPDIR/canonical-k8s/certs 2>&1
  fi

  if [ -d "${CK8S_CURRENT_DIR}/credentials" ]; then
    mkdir -p $TMPDIR/canonical-k8s/credentials
    ls -lah "${CK8S_CURRENT_DIR}/credentials" > $TMPDIR/canonical-k8s/credentials/files 2>&1
    cp -prf "${CK8S_CURRENT_DIR}/credentials"/* $TMPDIR/canonical-k8s/credentials 2>&1
  fi

  if [ -d "${CK8S_COMMON_DIR}/etc/containerd" ]; then
    mkdir -p $TMPDIR/canonical-k8s/containerd
    ls -lah "${CK8S_COMMON_DIR}/etc/containerd" > $TMPDIR/canonical-k8s/containerd/files 2>&1
    cp -prf "${CK8S_COMMON_DIR}/etc/containerd"/* $TMPDIR/canonical-k8s/containerd 2>&1
  fi
}

function set-kubeconfig() {
  if [ -n "$KUBECONFIG" ]; then
    techo "Using env KUBECONFIG: $KUBECONFIG"
  elif [ -f "$DEFAULT_KUBECONFIG" ]; then
    export KUBECONFIG="$DEFAULT_KUBECONFIG"
    techo "KUBECONFIG file exists and is readable. Defaulting to $KUBECONFIG"
  elif [ -f "/etc/kubernetes/admin.conf" ]; then
    export KUBECONFIG="/etc/kubernetes/admin.conf"
    techo "Using kubeadm admin.conf as KUBECONFIG"
  else
    techo "KUBECONFIG file ($DEFAULT_KUBECONFIG) does not exist."
  fi
}

function spectro-k8s-defaults() {
  if ! api-server-usable; then
    techo "API server unusable, skipping cluster namespace discovery"
    return
  fi

	IS_ENTERPRISE_CLUSTER=false
	if kubectl get ns --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null | grep 'hubble-system'; then
		IS_ENTERPRISE_CLUSTER=true
    CLUSTER_NAME="spectro-enterprise-cluster"
		techo "This is an Enterprise cluster. Collecting logs from Spectro namespaces"
	fi

	IS_PCG_CLUSTER=false
	if kubectl get deployment -n jet-system --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null | grep 'spectro-cloud-driver'; then
		IS_PCG_CLUSTER=true
    CLUSTER_NAME="spectro-pcg-cluster"
		techo "This is a PCG cluster. Collecting logs from Spectro namespaces"
	fi

  # Enterprise and PCG clusters use their own namespace list instead of SYSTEM_NAMESPACES.
  # cluster-<uid>, spectro-task-<uid> and system-upgrade-<uid> are still discovered below.
  if [[ "$IS_ENTERPRISE_CLUSTER" == true ]]; then
    SYSTEM_NAMESPACES=("${ENTERPRISE_NAMESPACES[@]}" "${EXTRA_NAMESPACES[@]}")
  elif [[ "$IS_PCG_CLUSTER" == true ]]; then
    SYSTEM_NAMESPACES=("${PCG_NAMESPACES[@]}" "${EXTRA_NAMESPACES[@]}")
  fi

  # An edge cluster keeps the SpectroCluster CR, the palette-edge-config ConfigMap,
  # the cert-details secrets and the cluster-management-agent in a namespace whose
  # name embeds the cluster UID (cluster-<uid>), and may use per-cluster variants of
  # spectro-task/system-upgrade. None of those can be listed statically, so discover
  # them instead of silently omitting the namespace that holds the cluster's own state.
  for NS in $(kubectl get ns --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null \
                | grep -E '^(cluster-|spectro-task-|system-upgrade-)'); do
    if [[ ! " ${SYSTEM_NAMESPACES[*]} " =~ " ${NS} " ]]; then
      techo "Discovered per-cluster namespace $NS"
      SYSTEM_NAMESPACES+=("$NS")
    fi
  done

  for NS in "${SYSTEM_NAMESPACES[@]}"; do
    if ! kubectl get ns "$NS" >/dev/null 2>&1; then
      for i in "${!SYSTEM_NAMESPACES[@]}"; do
        if [[ ${SYSTEM_NAMESPACES[i]} = "$NS" ]]; then
          unset 'SYSTEM_NAMESPACES[i]'
          techo "Namespace $NS not found in the cluster. Removing from the list."
        fi
      done
    fi
  done

  CLUSTER_NSS=$(kubectl get ns --output=custom-columns="Name:.metadata.name" --no-headers -l 'spectrocloud.com/cluster-name' 2>/dev/null)
  if [[ -z "${CLUSTER_NSS}" ]]; then
    CLUSTER_NSS=$(kubectl get ns -o=name | grep '^namespace/cluster-' | sed "s/^.\{10\}//")
  fi

  if [[ -z "${CLUSTER_NSS}" ]]; then
    techo "Palette cluster namespace is empty."
  else
    for NS in $(echo $CLUSTER_NSS | tr " " "\n"); do
      techo "Adding namespace $NS for logs collection."
      SYSTEM_NAMESPACES+=("$NS")

      if [[ "$NS" =~ [0-9a-fA-F\-]{8,} ]]; then
        CLUSTER_NS="$NS"
        techo "Cluster namespace: $CLUSTER_NS"
      fi
    done 
  fi

  SYSTEM_UPGRADE_UUID_NS=$(kubectl get ns -o=name | grep '^namespace/system-upgrade-' | sed "s/^.\{10\}//")
  if [[ -z "${SYSTEM_UPGRADE_UUID_NS}" ]]; then
    techo "System upgrade UUID namespace is empty."
  else
    for NS in $(echo $SYSTEM_UPGRADE_UUID_NS | tr " " "\n"); do
      techo "Adding namespace $NS for logs collection."
      SYSTEM_NAMESPACES+=("$NS")
    done
  fi

  SPECTRO_TASK_NS=$(kubectl get ns -o=name | grep '^namespace/spectro-task-' | sed "s/^.\{10\}//")
  if [[ -z "${SPECTRO_TASK_NS}" ]]; then
    techo "Spectro task UUID namespace is empty."
  else
    for NS in $(echo $SPECTRO_TASK_NS | tr " " "\n"); do
      techo "Adding namespace $NS for logs collection."
      SYSTEM_NAMESPACES+=("$NS")
    done
  fi

  # Enterprise and PCG clusters keep the CLUSTER_NAME set above
  if [[ "$IS_ENTERPRISE_CLUSTER" == true ]] || [[ "$IS_PCG_CLUSTER" == true ]]; then
    return 0
  fi

  CLUSTER_NAME=$(kubectl get spc -n "${CLUSTER_NS}" --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null)
	if [[ -z "${CLUSTER_NAME}" ]]; then
		techo "Cluster name is empty. Please check if the cluster is registered with Palette"
		CLUSTER_NAME="spectro-cluster"
	fi
}

function mongo-status() {
  [[ "$IS_ENTERPRISE_CLUSTER" != true ]] && return
  
  techo "Collecting MongoDB status"
  mkdir -p "${TMPDIR}/mongo"

  # Find all running mongo pods
  MONGO_PODS=$(kubectl get pods -n hubble-system --field-selector=status.phase=Running -o custom-columns="NAME:.metadata.name" --no-headers | grep mongo)
  
  if [[ -z "$MONGO_PODS" ]]; then
    echo "No running MongoDB pods found in hubble-system namespace" > "${TMPDIR}/mongo/status.txt"
    return
  fi

  # Use first pod to detect mongo shell and auth method
  FIRST_POD=$(echo "$MONGO_PODS" | head -1)

  # Try mongosh first, fall back to mongo for older versions (use full path)
  if kubectl exec -n hubble-system "$FIRST_POD" -c mongo -- which mongosh >/dev/null 2>&1; then
    MONGO_CMD=$(kubectl exec -n hubble-system "$FIRST_POD" -c mongo -- which mongosh 2>/dev/null)
  elif kubectl exec -n hubble-system "$FIRST_POD" -c mongo -- which mongo >/dev/null 2>&1; then
    MONGO_CMD=$(kubectl exec -n hubble-system "$FIRST_POD" -c mongo -- which mongo 2>/dev/null)
  else
    techo "Neither mongosh nor mongo command found in pod"
    echo "Neither mongosh nor mongo command found in pod" > "${TMPDIR}/mongo/status.txt"
    return
  fi
  techo "Using MongoDB shell: $MONGO_CMD"

  # Check if TLS is enabled (VerteX EC cluster)
  if kubectl exec -n hubble-system "$FIRST_POD" -c mongo -- test -f /var/mongodb/tls/ca.crt 2>/dev/null; then
    techo "Detected VerteX EC cluster (TLS enabled)"
    MONGO_AUTH='-u $MONGODB_INITDB_ROOT_USERNAME -p $MONGODB_INITDB_ROOT_PASSWORD --host $HOSTNAME --tls --tlsCAFile /var/mongodb/tls/ca.crt --tlsCertificateKeyFile /var/mongodb/tls/tls-combined.pem --tlsAllowInvalidHostnames'
  else
    techo "Detected standard EC cluster"
    DB_PASSWORD=$(kubectl get secret spectromongosecret -o jsonpath="{.data.mongoRootPassword}" -n hubble-system 2>/dev/null | base64 -d 2>/dev/null)
    if [[ -z "$DB_PASSWORD" ]]; then
      echo "Failed to retrieve MongoDB password" > "${TMPDIR}/mongo/status.txt"
      return
    fi
    MONGO_AUTH="-u root -p $DB_PASSWORD --authenticationDatabase admin"
  fi

  # Find a pod that's part of the replica set
  MONGO_POD=""
  for POD in $MONGO_PODS; do
    techo "Trying MongoDB pod: $POD"
    if kubectl exec -n hubble-system "$POD" -c mongo -- bash -c "$MONGO_CMD $MONGO_AUTH admin --quiet --eval 'rs.status()'" >/dev/null 2>&1; then
      MONGO_POD="$POD"
      techo "Using MongoDB pod: $MONGO_POD (replica set member)"
      break
    fi
    techo "Pod $POD is not a replica set member, trying next..."
  done

  if [[ -z "$MONGO_POD" ]]; then
    echo "No MongoDB pods found that are part of the replica set" > "${TMPDIR}/mongo/status.txt"
    return
  fi

  techo "Collecting MongoDB replica set status"
  kubectl exec -n hubble-system "$MONGO_POD" -c mongo -- bash -c "$MONGO_CMD $MONGO_AUTH admin --quiet --eval 'JSON.stringify(rs.status(), null, 2)'" > "${TMPDIR}/mongo/rs-status.json" 2>&1

  techo "Collecting MongoDB replica set configuration"
  kubectl exec -n hubble-system "$MONGO_POD" -c mongo -- bash -c "$MONGO_CMD $MONGO_AUTH admin --quiet --eval 'JSON.stringify(rs.conf(), null, 2)'" > "${TMPDIR}/mongo/rs-conf.json" 2>&1

  techo "Collecting MongoDB replication info"
  kubectl exec -n hubble-system "$MONGO_POD" -c mongo -- bash -c "$MONGO_CMD $MONGO_AUTH admin --quiet --eval 'rs.printReplicationInfo()'" > "${TMPDIR}/mongo/replication-info.txt" 2>&1

  techo "Collecting MongoDB per-pod disk usage (df)"
  : > "${TMPDIR}/mongo/disk-usage.txt"
  while IFS= read -r POD; do
    [ -n "$POD" ] || continue
    {
      echo "== $POD =="
      kubectl exec -n hubble-system "$POD" -c mongo -- df -h /var/lib/mongodb 2>&1
      echo
    } >> "${TMPDIR}/mongo/disk-usage.txt"
  done < <(printf '%s\n' "$MONGO_PODS")

  techo "Collecting MongoDB database + collection sizes"
  kubectl exec -n hubble-system "$MONGO_POD" -c mongo -- bash -c "$MONGO_CMD $MONGO_AUTH admin --quiet --eval '
    db.adminCommand({listDatabases:1}).databases.forEach(function(d){
      var s = db.getSiblingDB(d.name).stats(1024*1024);
      print(\"DB \"+d.name+\" storageSize(MB)=\"+s.storageSize+\" dataSize(MB)=\"+s.dataSize);
      db.getSiblingDB(d.name).getCollectionNames().forEach(function(c){
        var cs = db.getSiblingDB(d.name).getCollection(c).stats(1024*1024);
        print(\"  \"+d.name+\".\"+c+\" storageSize(MB)=\"+cs.storageSize+\" size(MB)=\"+cs.size+\" count=\"+cs.count);
      });
    });'" > "${TMPDIR}/mongo/db-collection-sizes.txt" 2>&1
}

function k8s-resources() {
  if ! kubectl version >/dev/null 2>&1; then
    techo "kubectl command not found"
    return
  fi

  techo "Collecting logs from following namespaces: ${SYSTEM_NAMESPACES[*]}"

  techo "Collecting k8s cluster-info"
  mkdir -p "${TMPDIR}/k8s/cluster-info"
  kubectl version -o yaml > "${TMPDIR}/k8s/cluster-info/cluster-version.yaml" 2>&1
  # With the real kubeconfig; through the proxy this would just show the proxy's address.
  KUBECONFIG="${REAL_KUBECONFIG:-$KUBECONFIG}" kubectl cluster-info > "${TMPDIR}/k8s/cluster-info/cluster-info" 2>&1

  techo "Collecting k8s cluster-info dump"
  mkdir -p "${TMPDIR}/k8s/cluster-info/dump"
  kubectl cluster-info dump --namespaces "$(IFS=,; echo "${SYSTEM_NAMESPACES[*]}")" --output-directory="${TMPDIR}/k8s/cluster-info/dump" --output=yaml 2>&1
  kubectl api-resources -o wide > "${TMPDIR}/k8s/cluster-info/api-resources" 2>&1

  techo "Collecting k8s resources"
  mkdir -p "${TMPDIR}/k8s/cluster-resources"
  for RESOURCE in "${API_RESOURCES[@]}"; do
    printf "\rCollecting k8s resource: %-50s" "${RESOURCE}"
    kubectl get "$RESOURCE" --all-namespaces --show-managed-fields -o yaml > "${TMPDIR}/k8s/cluster-resources/${RESOURCE}.yaml" 2>&1
  done
  printf "\n"

  techo "Collecting k8s namespaced resources"
  for RESOURCE in "${API_RESOURCES_NAMESPACED[@]}"; do
    mkdir -p "${TMPDIR}/k8s/cluster-resources/${RESOURCE}"
    printf "\rCollecting k8s namespaced resource: %-50s" "${RESOURCE}"
    for NS in "${SYSTEM_NAMESPACES[@]}"; do
      kubectl get "$RESOURCE" -n "$NS" --show-managed-fields -o yaml > "${TMPDIR}/k8s/cluster-resources/${RESOURCE}/${NS}.yaml" 2>&1
    done
  done
  printf "\n"

  techo "Collecting helm release secrets"
  mkdir -p "${TMPDIR}/k8s/cluster-resources/secrets"
  for NS in "${SYSTEM_NAMESPACES[@]}"; do
    kubectl get secret -n "$NS" --field-selector type=helm.sh/release.v1 --show-managed-fields -o yaml > "${TMPDIR}/k8s/cluster-resources/secrets/${NS}.yaml" 2>&1
  done

  techo "Collecting k8s custom-resources"
  mkdir -p "${TMPDIR}/k8s/cluster-resources/custom-resources"

  techo "Collecting k8s cluster-scoped custom-resources"
  CLUSTER_CRDS=$(kubectl get crd -o custom-columns=NAME:.metadata.name,SCOPE:.spec.scope --no-headers | grep "Cluster" | awk '{print $1}')
  for CRD in $CLUSTER_CRDS; do
    COUNT=$(kubectl get "$CRD" --no-headers 2>/dev/null | wc -l | xargs)
    if [ $COUNT -gt 0 ]; then
      printf "\rCollecting k8s cluster-scoped custom-resource: %-50s" "${CRD}"
      kubectl get "$CRD" --show-managed-fields -o yaml > "${TMPDIR}/k8s/cluster-resources/custom-resources/${CRD}.yaml" 2>&1
    fi
  done
  printf "\n"

  techo "Collecting k8s namespace-scoped custom-resources"
  NAMESPACED_CRDS=$(kubectl get crd -o custom-columns=NAME:.metadata.name,SCOPE:.spec.scope --no-headers | grep "Namespaced" | awk '{print $1}')
  for CRD in $NAMESPACED_CRDS; do
    ALL_COUNT=$(kubectl get "$CRD" -A --no-headers 2>/dev/null | wc -l | xargs)
    if [ $ALL_COUNT -gt 0 ]; then
      printf "\rCollecting k8s namespace-scoped custom-resource: %-50s" "${CRD}"
      for NS in "${SYSTEM_NAMESPACES[@]}"; do
        COUNT=$(kubectl get "$CRD" -n "$NS" --no-headers 2>/dev/null | wc -l | xargs)
        if [ $COUNT -gt 0 ]; then
          mkdir -p "${TMPDIR}/k8s/cluster-resources/custom-resources/${CRD}"
            kubectl get "$CRD" -n "$NS" --show-managed-fields -o yaml > "${TMPDIR}/k8s/cluster-resources/custom-resources/${CRD}/${NS}.yaml" 2>&1
          fi
      done
    fi
  done
  printf "\n"

  techo "Collecting k8s metrics"
  mkdir -p "${TMPDIR}/k8s/metrics"
  kubectl top nodes > "${TMPDIR}/k8s/metrics/nodes-metrics" 2>&1
  kubectl top pods --all-namespaces > "${TMPDIR}/k8s/metrics/pods-metrics" 2>&1
  kubectl top pods --all-namespaces --containers > "${TMPDIR}/k8s/metrics/pods-containers-metrics" 2>&1

  techo "Collecting logs from previous pods"
  mkdir -p "${TMPDIR}/k8s/previous-pod-logs"
  for NS in "${SYSTEM_NAMESPACES[@]}"; do
    for POD in $(kubectl get pods -n "$NS" --no-headers -o custom-columns="NAME:.metadata.name"); do
      LOGS=$(kubectl logs -n "$NS" "$POD" --all-containers --previous 2>&1)
      if [[ -n "$LOGS" ]]; then
        mkdir -p "${TMPDIR}/k8s/previous-pod-logs/${NS}/${POD}"
        echo "$LOGS" > "${TMPDIR}/k8s/previous-pod-logs/${NS}/${POD}/previous.log"
      fi
    done
  done
}

function var-log-pods() {
  techo "Collecting k8s pod logs"
  mkdir -p "${TMPDIR}/k8s/pod-logs"
  local NS DIR
  for NS in "${SYSTEM_NAMESPACES[@]}"; do
    for DIR in /var/log/pods/"${NS}"_*; do
      [ -d "$DIR" ] || continue
      cp -prf "$DIR" "${TMPDIR}/k8s/pod-logs" 2>&1
    done
  done
}

function opt-kubeadm-files() {
  if [ ! -d /opt/kubeadm ]; then
    techo "/opt/kubeadm does not exist"
    return
  fi

  techo "Collecting files from /opt/kubeadm"
  mkdir -p $TMPDIR/opt/kubeadm
  ls -lah /opt/kubeadm/ > $TMPDIR/opt/kubeadm/files 2>&1
  cp -p /opt/kubeadm/* $TMPDIR/opt/kubeadm 2>/dev/null
}

function kubeadm-manifests() {
  if [ ! -d /etc/kubernetes/manifests ]; then
    techo "/etc/kubernetes/manifests does not exist"
    return
  fi

  techo "Collecting static manifests from /etc/kubernetes/manifests"
  mkdir -p $TMPDIR/etc/kubernetes/manifests
  ls -lah /etc/kubernetes/manifests/ > $TMPDIR/etc/kubernetes/manifests/files 2>&1
  cp -p /etc/kubernetes/manifests/* $TMPDIR/etc/kubernetes/manifests 2>&1

    if ! command -v kubeadm >/dev/null 2>&1; then
    techo "kubeadm-manifests: kubeadm command not found"
    return
  fi
  kubeadm version -o yaml > $TMPDIR/etc/kubernetes/kubeadm-version.yaml 2>&1
}

CERT_SUMMARY=""

function cert-summary-init() {
  CERT_SUMMARY="${TMPDIR}/cert-expiry-summary.txt"
  local SYNC=""
  if command -v timedatectl >/dev/null 2>&1; then
    SYNC="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
    [ -n "$SYNC" ] || SYNC="$(timedatectl status 2>/dev/null | grep -i 'synchronized' | sed 's/^ *//')"
  fi
  {
    echo "Certificate Expiry Summary"
    echo "Generated: $(timestamp)"
    echo "Host time (UTC): $(date -u)"
    echo "Clock synchronized (NTP): ${SYNC:-unknown}"
    echo "Distribution: ${DISTRO:-unknown}"
    if api-server-usable; then
      echo "API server: usable"
    else
      echo "API server: unusable - ${API_UNREACHABLE_REASON}"
    fi
    echo ""
    echo "Status is judged against the host clock above."
    echo "Only public certificates are parsed; no private key material is read or copied."
  } > "$CERT_SUMMARY"
}

function cert-summary-append() {
  [ -n "$CERT_SUMMARY" ] && [ -s "$2" ] || return 0
  { echo ""; echo "== $1"; cat "$2"; } >> "$CERT_SUMMARY"
}

function cert-summary-finish() {
  [ -n "$CERT_SUMMARY" ] && [ -s "$CERT_SUMMARY" ] || return 0
  techo "Certificate expiry summary written to cert-expiry-summary.txt"
}

function cert-table-header() {
  printf '%-44s %-26s %-26s %s\n' "CERTIFICATE" "NOT BEFORE" "NOT AFTER" "STATUS"
  printf '%-44s %-26s %-26s %s\n' "-----------" "----------" "---------" "------"
}

function cert-row() {
  local LABEL="$1" CERT="$2" NOTBEFORE NOTAFTER STATUS
  NOTBEFORE=$(openssl x509 -in "$CERT" -noout -startdate 2>/dev/null | cut -d= -f2)
  NOTAFTER=$(openssl x509 -in "$CERT" -noout -enddate 2>/dev/null | cut -d= -f2)
  if [ -z "$NOTAFTER" ]; then
    STATUS="UNREADABLE"
  elif ! openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null 2>&1; then
    STATUS="EXPIRED"
  elif ! openssl x509 -in "$CERT" -noout -checkend 2592000 >/dev/null 2>&1; then
    STATUS="EXPIRES <30d"
  else
    STATUS="ok"
  fi
  printf '%-44s %-26s %-26s %s\n' "$LABEL" "$NOTBEFORE" "$NOTAFTER" "$STATUS"
}

# summarize-certs writes one line per certificate with its validity window and a
# status, using nothing but openssl. On a cluster whose control-plane certificates
# have expired the API server is unreachable and etcd is down with it, so this file
# is often the only place a bundle can answer "what expired, and when" -- reading it
# should not require opening 20 `openssl x509 -text` dumps.
# $1 = directory to scan, $2 = output file
function summarize-certs() {
  local DIR="$1" OUT="$2" CERT

  [ -d "$DIR" ] || return
  command -v openssl >/dev/null 2>&1 || return

  {
    cert-table-header
    while read -r CERT; do
      [ -n "$CERT" ] || continue
      case "$CERT" in
        *.pem) openssl x509 -in "$CERT" -noout >/dev/null 2>&1 || continue ;;
      esac
      cert-row "${CERT#$DIR/}" "$CERT"
    done < <(find "$DIR" -maxdepth 2 \( -type f -o -type l \) \( -name "*.crt" -o -name "*.pem" \) | sort)
  } > "$OUT" 2>&1
  cert-summary-append "$DIR" "$OUT"
}

function kubeconfig-certs() {
  local OUT="$1"; shift
  local KC USER KIND VALUE TMPCERT
  command -v openssl >/dev/null 2>&1 || return
  TMPCERT="$(mktemp 2>/dev/null || echo "/tmp/.sb-kc-cert.$$")"

  {
    cert-table-header
    for KC in "$@"; do
      [ -n "$KC" ] || continue
      if [ ! -f "$KC" ]; then
        printf '%-44s %s\n' "$KC" "not found"
        continue
      fi
      while IFS='|' read -r USER KIND VALUE; do
        [ -n "$USER" ] || continue
        case "$KIND" in
          data)
            if [ -n "$VALUE" ] && echo "$VALUE" | base64 -d > "$TMPCERT" 2>/dev/null; then
              cert-row "$(basename "$KC"):$USER" "$TMPCERT"
            else
              printf '%-44s %s\n' "$(basename "$KC"):$USER" "client-certificate-data not decodable"
            fi ;;
          file)
            if [ -f "$VALUE" ]; then
              cert-row "$(basename "$KC"):$USER" "$VALUE"
              printf '%-44s %s\n' "" "-> $VALUE"
            else
              printf '%-44s %s\n' "$(basename "$KC"):$USER" "client-certificate $VALUE not found"
            fi ;;
          *)
            printf '%-44s %s\n' "$(basename "$KC"):$USER" "no client certificate (token or other auth)" ;;
        esac
      done < <(awk '
        /^users:/ { inusers=1; next }
        inusers && /^[^ -]/ { inusers=0 }
        inusers && /^ *- name:/ { if (name != "") print name "|" kind "|" value; name=$3; kind="none"; value="" }
        inusers && /client-certificate-data:/ { kind="data"; value=$2 }
        inusers && /client-certificate:/ { kind="file"; value=$2 }
        END { if (name != "") print name "|" kind "|" value }' "$KC")
    done
  } > "$OUT" 2>&1
  rm -f "$TMPCERT"
  cert-summary-append "kubeconfig client certificates (${OUT#$TMPDIR/})" "$OUT"
}

function existing-files() {
  local F
  for F in "$@"; do [ -f "$F" ] && echo "$F"; done
}

function host-certs() {
  if ! command -v openssl >/dev/null 2>&1; then
    techo "host-certs: openssl command not found, skipping certificate collection"
    return
  fi
  cert-summary-init
  kubeadm-certs
  rancher-certs rke2 "${RKE2_DATA_DIR:-/var/lib/rancher/rke2}"
  rancher-certs k3s "${K3S_DATA_DIR:-/var/lib/rancher/k3s}"
  cert-summary-finish
}

function kubeadm-certs() {

  if ! command -v openssl >/dev/null 2>&1; then
    techo "kubeadm-certs: openssl command not found"
    return
  fi

  if [ -d /etc/kubernetes/pki/ ]
    then
      techo "Collecting k8s kubeadm directory state"
      mkdir -p $TMPDIR/etc/kubernetes/pki/{server,kubelet}

      ls -lah /etc/kubernetes/ > $TMPDIR/etc/kubernetes/files 2>&1
      ls -lahR --time-style=full-iso /etc/kubernetes/pki/ > $TMPDIR/etc/kubernetes/pki/files 2>&1

      techo "Collecting k8s kubeadm certificates"
      SERVER_CERTS=$(find /etc/kubernetes/pki/ -maxdepth 2 -type f -name "*.crt" | grep -v "\-ca.crt$")
      for CERT in $SERVER_CERTS
        do
          openssl x509 -in $CERT -text -noout > $TMPDIR/etc/kubernetes/pki/server/$(basename $CERT) 2>&1
      done

      # The CAs are excluded above because they are not what expires day to day, but
      # their validity window dates the cluster and tells a CA rotation apart from a
      # leaf expiry -- so record them.
      mkdir -p $TMPDIR/etc/kubernetes/pki/ca
      CA_CERTS=$(find /etc/kubernetes/pki/ -maxdepth 2 -type f \( -name "ca.crt" -o -name "*-ca.crt" \))
      for CERT in $CA_CERTS
        do
          openssl x509 -in $CERT -noout -subject -issuer -dates > $TMPDIR/etc/kubernetes/pki/ca/$(basename $CERT) 2>&1
      done

      summarize-certs /etc/kubernetes/pki "$TMPDIR/etc/kubernetes/pki/cert-expiry-summary"
      if [ -d /var/lib/kubelet/pki ]; then
        ls -lah --time-style=full-iso /var/lib/kubelet/pki/ > $TMPDIR/etc/kubernetes/pki/kubelet/files 2>&1
        summarize-certs /var/lib/kubelet/pki "$TMPDIR/etc/kubernetes/pki/kubelet-cert-expiry-summary"
      fi

      KUBECONFIGS=(/etc/kubernetes/admin.conf /etc/kubernetes/super-admin.conf /etc/kubernetes/controller-manager.conf
                   /etc/kubernetes/scheduler.conf /etc/kubernetes/kubelet.conf /var/lib/kubelet/kubeconfig /run/kubeconfig)
      if [ -n "$KUBECONFIG" ] && [[ ! " ${KUBECONFIGS[*]} " =~ " ${KUBECONFIG} " ]]; then
        KUBECONFIGS+=("$KUBECONFIG")
      fi
      kubeconfig-certs "$TMPDIR/etc/kubernetes/kubeconfig-cert-expiry" "${KUBECONFIGS[@]}"

      if command -v kubeadm >/dev/null 2>&1; then
        timeout 30 kubeadm certs check-expiration > $TMPDIR/etc/kubernetes/kubeadm-certs-check-expiration 2>&1
        cert-summary-append "kubeadm certs check-expiration" "$TMPDIR/etc/kubernetes/kubeadm-certs-check-expiration"
      fi

      # `kubeadm certs renew all` is normally run after taking a copy of the PKI. Those
      # copies hold the *expired* certificates, which are the only record of what the
      # validity window actually was before recovery -- collect their dates too.
      for BAK in /etc/kubernetes/pki.bak* /etc/kubernetes/pki-backup*
        do
          [ -d "$BAK" ] || continue
          techo "Collecting certificate dates from PKI backup $BAK"
          BAK_DIR="$TMPDIR/etc/kubernetes/pki-backups/$(basename $BAK)"
          mkdir -p "$BAK_DIR"
          ls -lahR "$BAK" > "$BAK_DIR/files" 2>&1
          for CERT in $(find "$BAK" -maxdepth 2 -type f -name "*.crt")
            do
              openssl x509 -in $CERT -noout -subject -issuer -dates > "$BAK_DIR/$(basename $CERT)" 2>&1
          done
          summarize-certs "$BAK" "$BAK_DIR/cert-expiry-summary"
      done
      if [ -d /var/lib/kubelet/pki/ ]; then
        techo "Collecting kubelet certificates"
        AGENT_CERTS=$(find /var/lib/kubelet/pki/ -maxdepth 2 -type f -name "*.crt" | grep -v "\-ca.crt$")
        for CERT in $AGENT_CERTS
          do
            openssl x509 -in $CERT -text -noout > $TMPDIR/etc/kubernetes/pki/kubelet/$(basename $CERT) 2>&1
        done
      fi
  fi

}

function kubeadm-etcd() {

  KUBEADM_ETCD_DIR="/etc/kubernetes"
  KUBEADM_ETCD_CERTS="/etc/kubernetes/pki/etcd/"

  if ! command -v etcdctl >/dev/null 2>&1; then
    techo "kubeadm-etcd: etcdctl command not found"
    return
  fi

  if [ -d $KUBEADM_ETCD_DIR ]; then
    techo "Collecting kubeadm etcd info"
    mkdir -p $TMPDIR/etcd
    ETCDCTL_ENDPOINTS=$(etcdctl --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt --write-out="simple" endpoint status | cut -d "," -f 1)

    etcdctl version > $TMPDIR/etcd/version 2>&1
    etcdctl --endpoints=$ETCDCTL_ENDPOINTS --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt --write-out table endpoint status > $TMPDIR/etcd/endpointstatus 2>&1
    etcdctl --endpoints=$ETCDCTL_ENDPOINTS --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt endpoint health > $TMPDIR/etcd/endpointhealth 2>&1
    etcdctl --endpoints=$ETCDCTL_ENDPOINTS --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt alarm list > $TMPDIR/etcd/alarmlist 2>&1
    etcdctl --endpoints=$ETCDCTL_ENDPOINTS --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt member list --write-out table > $TMPDIR/etcd/memberlist 2>&1
    
    etcdctl --endpoints=$ETCDCTL_ENDPOINTS --cert ${KUBEADM_ETCD_CERTS}/server.crt --key ${KUBEADM_ETCD_CERTS}/server.key --cacert ${KUBEADM_ETCD_CERTS}/ca.crt --write-out table endpoint status --cluster > $TMPDIR/etcd/cluster_endpointstatus 2>&1
  fi

  if [ -d ${KUBEADM_ETCD_DIR} ]; then
    find ${KUBEADM_ETCD_DIR} -type f -exec ls -la {} \; > $TMPDIR/etcd/findserverdbetcd 2>&1
  fi

}

function canonical-k8s-dqlite() {
  techo "Collecting Canonical k8s dqlite info"
  DQLITE_DIR="/var/snap/k8s/common/var/lib/k8s-dqlite"
  K8SD_DIR="/var/snap/k8s/common/var/lib/k8sd/state"
  
  mkdir -p "$TMPDIR/dqlite"
  
  # Collect dqlite cluster info and certificates
  if [ -d "${DQLITE_DIR}" ]; then
    ls -lah "${DQLITE_DIR}" > "$TMPDIR/dqlite/dqlite-files" 2>&1
    
    # Copy dqlite certificates (parsed, not raw keys)
    if [ -f "${DQLITE_DIR}/cluster.crt" ] && command -v openssl >/dev/null 2>&1; then
      openssl x509 -in "${DQLITE_DIR}/cluster.crt" -text -noout > "$TMPDIR/dqlite/cluster-cert-info" 2>&1
    fi
  fi
  
  # Collect k8sd state info
  if [ -d "${K8SD_DIR}" ]; then
    ls -lah "${K8SD_DIR}" > "$TMPDIR/dqlite/k8sd-state-files" 2>&1
    
    # Copy k8sd certificates (parsed, not raw keys)  
    if [ -f "${K8SD_DIR}/cluster.crt" ] && command -v openssl >/dev/null 2>&1; then
      openssl x509 -in "${K8SD_DIR}/cluster.crt" -text -noout > "$TMPDIR/dqlite/k8sd-cluster-cert-info" 2>&1
    fi
    if [ -f "${K8SD_DIR}/server.crt" ] && command -v openssl >/dev/null 2>&1; then
      openssl x509 -in "${K8SD_DIR}/server.crt" -text -noout > "$TMPDIR/dqlite/k8sd-server-cert-info" 2>&1
    fi
  fi
}

function canonical-k8s-snap-info() {
  if ! command -v snap >/dev/null 2>&1; then
    return
  fi
  mkdir -p "$TMPDIR/snap"
  snap info k8s > "$TMPDIR/snap/k8s-info" 2>&1
}

function rancher-certs() {
  local NAME="$1" DIR="$2" CERT
  [ -d "$DIR" ] || return
  command -v openssl >/dev/null 2>&1 || return

  techo "Collecting ${NAME} directory state"
  mkdir -p $TMPDIR/${NAME}/directories $TMPDIR/${NAME}/certs/{agent,server,ca}
  ls -lah ${DIR}/agent > $TMPDIR/${NAME}/directories/${NAME}agent 2>&1
  ls -lahR ${DIR}/server/manifests > $TMPDIR/${NAME}/directories/${NAME}servermanifests 2>&1
  ls -lahR --time-style=full-iso ${DIR}/server/tls > $TMPDIR/${NAME}/directories/${NAME}servertls 2>&1

  techo "Collecting ${NAME} certificates"
  for CERT in $(find ${DIR}/agent -maxdepth 1 -type f -name "*.crt" 2>/dev/null | grep -v "\-ca.crt$"); do
    openssl x509 -in $CERT -text -noout > $TMPDIR/${NAME}/certs/agent/$(basename $CERT) 2>&1
  done
  summarize-certs ${DIR}/agent "$TMPDIR/${NAME}/certs/agent-cert-expiry-summary"

  if [ -d ${DIR}/server/tls ]; then
    techo "Collecting ${NAME} server certificates"
    for CERT in $(find ${DIR}/server/tls -maxdepth 1 -type f -name "*.crt" | grep -v "\-ca.crt$"); do
      openssl x509 -in $CERT -text -noout > $TMPDIR/${NAME}/certs/server/$(basename $CERT) 2>&1
    done
    summarize-certs ${DIR}/server/tls "$TMPDIR/${NAME}/certs/cert-expiry-summary"

    # CA validity windows date the cluster and separate a CA rotation from a leaf expiry.
    for CERT in $(find ${DIR}/server/tls -maxdepth 2 -type f -name "*-ca.crt"); do
      openssl x509 -in $CERT -noout -subject -issuer -dates > $TMPDIR/${NAME}/certs/ca/$(basename $CERT) 2>&1
    done
  fi

  kubeconfig-certs "$TMPDIR/${NAME}/certs/kubeconfig-cert-expiry" \
    $(existing-files ${DIR}/server/cred/*.kubeconfig ${DIR}/agent/*.kubeconfig /etc/rancher/${NAME}/${NAME}.yaml)
}

function helm-logs() {
  if [ ! -f "$STYLUS_ROOT/opt/spectrocloud/bin/helm" ]; then
    techo "Helm binary not found at /opt/spectrocloud/bin/helm"
    return
  fi

  mkdir -p "$TMPDIR/helm"
  $STYLUS_ROOT/opt/spectrocloud/bin/helm list --all --all-namespaces > "$TMPDIR/helm/helm-list.log" 2>&1
  $STYLUS_ROOT/opt/spectrocloud/bin/helm repo list > "$TMPDIR/helm/helm-repo.log" 2>&1
  $STYLUS_ROOT/opt/spectrocloud/bin/helm version > "$TMPDIR/helm/helm-version.log" 2>&1
  $STYLUS_ROOT/opt/spectrocloud/bin/helm env > "$TMPDIR/helm/helm-env.log" 2>&1
  $STYLUS_ROOT/opt/spectrocloud/bin/helm plugin list > "$TMPDIR/helm/helm-plugin-list.log" 2>&1
}

# Palette's certificate renewal records its state in objects the generic collectors
# deliberately skip: the per-node cert-details secrets (secrets are not collected
# wholesale, and rightly so), the renewal threshold ConfigMap, the SpectroCluster
# annotations that trigger a renewal, and the node labels crony writes when a
# renewal task completes. Without these a bundle can show a healthy cluster and
# say nothing about why an expiry was never acted on.
#
# The certificate-details payload is certificate names, issue dates and expiry
# dates only (domain.CertificateDetails) - no key material - so it is decoded and
# included. No other secret content is touched.
function cert-renewal-state() {
  techo "Collecting Palette certificate renewal state"
  local OUT="${TMPDIR}/cert-renewal"
  mkdir -p "$OUT"

  kubectl get secret -A -l spectrocloud.com/cert-details \
    -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,CREATED:.metadata.creationTimestamp,PROGRESS:.metadata.annotations.spectrocloud\.com/cert-renewal-progress' \
    > "$OUT/cert-details-secrets" 2>&1

  while read -r NS NAME; do
    [ -z "$NS" ] && continue
    kubectl get secret -n "$NS" "$NAME" -o jsonpath='{.data.certificate-details}' 2>/dev/null \
      | base64 -d > "$OUT/${NAME}.yaml" 2>&1
  done < <(kubectl get secret -A -l spectrocloud.com/cert-details \
             -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name' --no-headers 2>/dev/null)

  # renewal threshold: palette-edge-config, key cert-renewal-day (default 30)
  kubectl get cm -A --field-selector metadata.name=palette-edge-config -o yaml \
    > "$OUT/palette-edge-config.yaml" 2>&1

  # the annotations that trigger a renewal, and when they were last written
  kubectl get spectroclusters.cluster.spectrocloud.com -A \
    -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,MANUAL:.metadata.annotations.spectrocloud\.com/cert-renew-timestamp,AUTO:.metadata.annotations.spectrocloud\.com/auto-cert-renew-timestamp' \
    > "$OUT/spectrocluster-cert-annotations" 2>&1

  # crony stamps the task hash onto each node it has successfully run the task on;
  # a node whose label lags the task's latestHash did not complete the renewal
  kubectl get spectrosystemtasks.cluster.spectrocloud.com -A -o yaml > "$OUT/spectrosystemtasks.yaml" 2>&1
  kubectl get nodes --show-labels > "$OUT/node-labels" 2>&1
  kubectl get jobs -A -l controller=crony -o wide > "$OUT/crony-jobs" 2>&1
}

function crictl-logs() {
  if ! crictl --version >/dev/null 2>&1; then
    techo "crictl command not found"
    return
  fi

  techo "Collecting crictl logs using flags ${CRICTL_FLAGS}"
  mkdir -p $TMPDIR/${DISTRO}/crictl
  if !  crictl ps > /dev/null 2>&1; then
    techo "[!] Containerd is offline, skipping crictl collection"
    return
  else
    crictl ps -a > $TMPDIR/${DISTRO}/crictl/psa 2>&1
    crictl pods > $TMPDIR/${DISTRO}/crictl/pods 2>&1
    crictl info > $TMPDIR/${DISTRO}/crictl/info 2>&1
    crictl stats -a > $TMPDIR/${DISTRO}/crictl/statsa 2>&1
    crictl version > $TMPDIR/${DISTRO}/crictl/version 2>&1
    crictl images > $TMPDIR/${DISTRO}/crictl/images 2>&1
    crictl imagefsinfo > $TMPDIR/${DISTRO}/crictl/imagefsinfo 2>&1
    crictl stats -a > $TMPDIR/${DISTRO}/crictl/statsa 2>&1

    CONTAINERS=$(crictl ps -a -q)
    mkdir -p "$TMPDIR/${DISTRO}/crictl/logs"
    for container_id in $CONTAINERS; do
      container_name=$(crictl inspect "$container_id" | jq -r '.status.metadata.name')
      if [ -z "$container_name" ] || [ "$container_name" == "null" ]; then
        container_name="$container_id"
      fi
      crictl logs $CRICTL_FLAGS "$container_id" > "$TMPDIR/${DISTRO}/crictl/logs/${container_name}_${container_id:0:12}.log" 2>&1
    done
  fi
}

function networking-info() {
  techo "Collecting network info"
  mkdir -p $TMPDIR/networking
  iptables-save > $TMPDIR/networking/iptablessave 2>&1
  ip6tables-save > $TMPDIR/networking/ip6tablessave 2>&1
  if [ ! "${OSRELEASE}" = "sles" ]
    then
      IPTABLES_FLAGS="--wait 1"
  fi
  iptables $IPTABLES_FLAGS --numeric --verbose --list --table mangle > $TMPDIR/networking/iptablesmangle 2>&1
  iptables $IPTABLES_FLAGS --numeric --verbose --list --table nat > $TMPDIR/networking/iptablesnat 2>&1
  iptables $IPTABLES_FLAGS --numeric --verbose --list > $TMPDIR/networking/iptables 2>&1
  ip6tables $IPTABLES_FLAGS --numeric --verbose --list --table mangle > $TMPDIR/networking/ip6tablesmangle 2>&1
  ip6tables $IPTABLES_FLAGS --numeric --verbose --list --table nat > $TMPDIR/networking/ip6tablesnat 2>&1
  ip6tables $IPTABLES_FLAGS --numeric --verbose --list > $TMPDIR/networking/ip6tables 2>&1
  if command -v nft >/dev/null 2>&1; then
    nft list ruleset  > $TMPDIR/networking/nft_ruleset 2>&1
  fi
  if command -v netstat >/dev/null 2>&1; then
    netstat --programs --all --numeric --tcp --udp > $TMPDIR/networking/netstat 2>&1
    netstat --statistics > $TMPDIR/networking/netstatistics 2>&1
  fi
  if command -v ipvsadm >/dev/null 2>&1; then
    ipvsadm -ln > $TMPDIR/networking/ipvsadm 2>&1
  fi
  if [ -f /proc/net/xfrm_stat ]
    then
      cat /proc/net/xfrm_stat > $TMPDIR/networking/procnetxfrmstat 2>&1
  fi
  if command -v ip >/dev/null 2>&1; then
    ip addr show > $TMPDIR/networking/ipaddrshow 2>&1
    ip route show table all > $TMPDIR/networking/iproute 2>&1
    ip neighbour > $TMPDIR/networking/ipneighbour 2>&1
    ip rule show > $TMPDIR/networking/iprule 2>&1
    ip -s link show > $TMPDIR/networking/iplinkshow 2>&1
    ip -6 neighbour > $TMPDIR/networking/ipv6neighbour 2>&1
    ip -6 rule show > $TMPDIR/networking/ipv6rule 2>&1
    ip -6 route show > $TMPDIR/networking/ipv6route 2>&1
    ip -6 addr show > $TMPDIR/networking/ipv6addrshow 2>&1
  fi
  if command -v ifconfig >/dev/null 2>&1; then
    ifconfig -a > $TMPDIR/networking/ifconfiga
  fi
  if command -v ss >/dev/null 2>&1; then
    ss -anp > $TMPDIR/networking/ssanp 2>&1
    ss -itan > $TMPDIR/networking/ssitan 2>&1
    ss -uapn > $TMPDIR/networking/ssuapn 2>&1
    ss -wapn > $TMPDIR/networking/sswapn 2>&1
    ss -xapn > $TMPDIR/networking/ssxapn 2>&1
    ss -4apn > $TMPDIR/networking/ss4apn 2>&1
    ss -6apn > $TMPDIR/networking/ss6apn 2>&1
    ss -tunlp6 > $TMPDIR/networking/sstunlp6 2>&1
    ss -tunlp4 > $TMPDIR/networking/sstunlp4 2>&1
  fi
  if [ -d /etc/cni/net.d/ ]; then
    mkdir -p $TMPDIR/networking/cni
    cp -r -p /etc/cni/net.d/* $TMPDIR/networking/cni 2>&1
  fi

}

function help() {
  echo "SpectroCloud Edge support bundle collector
  Usage: support-bundle-edge.sh [ flags ]

  All flags are optional

  # general flags
  -d    Output directory for temporary storage and .tar.gz archive (ex: -d /var/tmp)
  -s    Start day of journald log collection. Specify the number of days before the current time (ex: -s 7)
  -e    End day of journald log collection. Specify the number of days before the current time (ex: -e 5)
  -S    Start date of journald log collection. (ex: -S 2024-01-01)
  -E    End date of journald log collection. (ex: -E 2024-01-01)
  -l    Number of log lines to collect from journald logs. (ex: -l 500000)
  -j    Additional journald logs to collect. (ex: -j cloud-init,cloud-init-local)

  # kubernetes specific flags
  -n    Additional namespaces to collect logs from. (ex: -n hello-universe,hello-world)
  -r    Additional namespace scoped resources to collect. (ex: -r certificates.cert-manager.io,clusterissuers.cert-manager.io)
  -R    Additional cluster scoped resources to collect. (ex: -R clusterissuers.cert-manager.io,clusterissuers.cert-manager.io)
  -P    Do not use kubectl proxy; every kubectl call connects to the API server directly.

  "
}

# Check if the script is being run as root
if [[ $EUID -ne 0 ]] && [[ "${DEV}" == "" ]]
  then
    help
    techo "This script must be run as root"
    exit 1
fi

while getopts "d:s:e:S:E:l:n:r:R:j:Ph" opt; do
  case $opt in
  d)
    MKTEMP_BASEDIR="-p ${OPTARG}"
    techo "Using custom output directory: $MKTEMP_BASEDIR"
    ;;
  s)
    START_DAY=${OPTARG}
    START=$(date -d "$START_DAY days ago" +%Y-%m-%d)
    SINCE_FLAG="--since $START"
    JOURNALD_FLAGS+=" ${SINCE_FLAG}"
    techo "Logging since $START"
    ;;
  e)
    END_DAY=${OPTARG}
    END=$(date -d "$END_DAY days ago" +%Y-%m-%d)
    UNTIL_FLAG="--until $END"
    JOURNALD_FLAGS+=" ${UNTIL_FLAG}"
    techo "Logging until $END"
    ;;
  S)
    SINCE_FLAG="--since ${OPTARG}"
    JOURNALD_FLAGS+=" ${SINCE_FLAG}"
    techo "Collecting logs starting ${OPTARG}"
    ;;
  E)
    UNTIL_FLAG="--until ${OPTARG}"
    JOURNALD_FLAGS+=" ${UNTIL_FLAG}"
    techo "Collecting logs until ${OPTARG}"
    ;;
  l)
    NUM_LINES="${OPTARG}"
    JOURNALD_FLAGS+=" -n ${NUM_LINES}"
    CRICTL_FLAGS+=" --tail=${NUM_LINES}"
    techo "Collecting most recent ${OPTARG} from journald and crictl logs"
    ;;
  n)
    NAMESPACES=${OPTARG}
    techo "Collecting logs for additional namespaces $NAMESPACES"
    for NS in $(echo $NAMESPACES | tr "," "\n"); do
      SYSTEM_NAMESPACES+=("$NS")
      EXTRA_NAMESPACES+=("$NS")
    done
    ;;
  r)
    RESOURCES=${OPTARG}
    techo "Collecting logs for additional namespaced resources $RESOURCES"
    for RESOURCE in $(echo $RESOURCES | tr "," "\n"); do
      API_RESOURCES_NAMESPACED+=("$RESOURCE")
    done
    ;;
  R)
    RESOURCES=${OPTARG}
    techo "Collecting logs for additional resources $RESOURCES"
    for RESOURCE in $(echo $RESOURCES | tr "," "\n"); do
      API_RESOURCES+=("$RESOURCE")
    done
    ;;
  j)
    RESOURCES=${OPTARG}
    techo "Collecting additional journald logs $RESOURCES"
    for RESOURCE in $(echo $RESOURCES | tr "," "\n"); do
      JOURNALD_LOGS+=("$RESOURCE")
    done
    ;;
  P)
    USE_PROXY=false
    techo "Not using kubectl proxy"
    ;;
  h)
    help && exit 0
    ;;
  *)
    help && exit 1
    ;;
  esac
done

load-env
defaults
setup
sherlock
system-info
chronyd-info
networking-info
var-log
journald-log
storage-info
# gpu-info needs kubectl reachable (to fall back to `kubectl exec` when
# rocm-smi/amd-smi aren't installed on the host — which is the norm on
# Kairos), so set-kubeconfig has to run first.
set-kubeconfig
api-server-gate
# Stop the proxy however the script ends, so it can't outlive an interrupted run. Without job
# control a background process ignores Ctrl-C, so the proxy would otherwise be left behind.
trap proxy-stop EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
proxy-start
gpu-info

stylus-files

crictl-logs
spectro-k8s-defaults
validate-namespace-coverage
# k8s-resources and mongo-status are the only collectors that need a working API
# server; everything below reads the host filesystem, journald or etcdctl and is
# most valuable precisely when the API server is down.
if [ "${SKIP_K8S_COLLECTION}" != "true" ]; then
  k8s-resources
  cert-renewal-state
fi
host-certs

if [ "${DISTRO}" = "kubeadm" ]; then
  var-log-pods
  opt-kubeadm-files
  kubeadm-manifests
  kubeadm-etcd
fi

if [ "${DISTRO}" = "k3s" ]; then
  var-log-pods
  # TODO: k3s manifests, certs, etcd collection and logs
fi

# TODO: rke2 info

if [ "${DISTRO}" = "canonical" ]; then
  canonical-k8s-files
  var-log-pods
  canonical-k8s-dqlite
  canonical-k8s-snap-info
fi

if [ "${SKIP_K8S_COLLECTION}" != "true" ]; then
  mongo-status
fi
helm-logs
proxy-stop
if ! archive; then
  cleanup
  exit 1
fi
cleanup
