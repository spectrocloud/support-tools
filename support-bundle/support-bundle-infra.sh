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

SB_VERSION=20261225+8777798

# set -e
# set -x

SYSTEM_NAMESPACES=(amd-gpu-operator capa-system capi-kubeadm-bootstrap-system capi-kubeadm-control-plane-system capi-system capi-webhook-system cert-manager default gpu-operator grafana harbor headlamp keycloak konveyor-forklift kube-system kube-public kubernetes-dashboard kubevirt launchpad-ai longhorn-system metallb-system os-patch palette-system piraeus-system reach-system rook-ceph spectro-system spectro-task system-upgrade traefik victoria-metrics vm-dashboard zot-system)
# Enterprise (self-hosted Palette / VerteX) and PCG clusters only collect from the Spectro namespaces below.
# Reference: https://docs.spectrocloud.com/architecture/palette-namespaces-pods/
ENTERPRISE_NAMESPACES=(capi-webhook-system cert-manager cp-system hubble-system imageswap-system ingress-nginx ingress-traefik jet-system kube-public kube-system os-patch palette-system piraeus-system reach-system spectro-mgmt ui-system zot-system)
PCG_NAMESPACES=(capi-webhook-system cert-manager jet-system kube-public kube-system os-patch palette-system reach-system)
# Namespaces passed with -n
EXTRA_NAMESPACES=()

API_RESOURCES=(apiservices clusterroles clusterrolebindings crds csr mutatingwebhookconfigurations namespaces nodes priorityclasses pv storageclasses validatingwebhookconfigurations volumeattachments)

API_RESOURCES_NAMESPACED=(apiservices configmaps cronjobs daemonsets deployments endpoints endpointslices events hpa ingress jobs leases limitranges networkpolicies poddisruptionbudgets pods pvc replicasets resourcequotas roles rolebindings services serviceaccounts statefulsets)

function is-kubeconfig-set() {
	if [[ -z "${KUBECONFIG}" ]]; then
		return 1
	fi
	return 0
}

function spectro-k8s-defaults() {
  if ! command -v kubectl >/dev/null 2>&1; then
    techo "k8s-resources: kubectl command not found"
    return
  fi

	IS_ENTERPRISE_CLUSTER=false
	if kubectl get ns --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null | grep 'hubble-system'; then
		IS_ENTERPRISE_CLUSTER=true
    CLUSTER_NAME="spectro-enterprise-cluster"
		techo "This is an Enterprise cluster. Collecting logs from Spectro namespaces"
	fi

	IS_PCG_CLUSTER=false
	if [[ "$IS_ENTERPRISE_CLUSTER" == false ]] && kubectl get deployment -n jet-system --output=custom-columns="Name:.metadata.name" --no-headers 2>/dev/null | grep 'jet'; then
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
  # With the real kubeconfig: through the proxy this would show the proxy's address.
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

# Each kubectl call authenticates and opens a new TLS connection, re-running any exec-plugin
# (aws-iam-authenticator, gke-gcloud-auth-plugin, kubelogin, ...) every time. One `kubectl proxy`
# authenticates once and holds the connection; the script reaches it over loopback with a
# credential-free kubeconfig. Disable with -P.
USE_PROXY=true
PROXY_PID=""
PROXY_DIR=""
REAL_KUBECONFIG=""

function proxy-start() {
  [[ "$USE_PROXY" == true ]] || return 0
  command -v kubectl >/dev/null 2>&1 || return 0

  # Authenticate in the foreground first, so a plugin needing an interactive login (SSO, device
  # code) can prompt and cache it; the proxy itself has no terminal.
  if ! kubectl get --raw=/version >/dev/null; then
    techo "kubectl proxy: the cluster is not reachable with the current kubeconfig; not using the proxy"
    return 0
  fi

  PROXY_DIR=$(mktemp -d $MKTEMP_BASEDIR) || { PROXY_DIR=""; return 0; }
  # --port=0 picks a free port and prints it. --reject-paths keeps exec (the MongoDB collection
  # needs it) but rejects attach; --reject-methods drops PUT/PATCH/DELETE. The port is NOT
  # read-only: POST (exec, kubectl auth can-i) is still allowed, and it carries the caller's credentials.
  command kubectl proxy --address=127.0.0.1 --port=0 \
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
  CONTEXT_NS=$(command kubectl config view --minify -o jsonpath='{.contexts[0].context.namespace}' 2>/dev/null)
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
  if ! KUBECONFIG="$PROXY_DIR/kubeconfig" command kubectl get --raw=/version >/dev/null 2>&1; then
    techo "kubectl proxy is not serving requests; connecting directly. Proxy output: $(<"$PROXY_DIR/proxy.log")"
    proxy-stop
    return 0
  fi

  REAL_KUBECONFIG="$KUBECONFIG"
  export KUBECONFIG="$PROXY_DIR/kubeconfig"
  techo "Using kubectl proxy on 127.0.0.1:${PORT}: one connection and one credential for the whole run (-P to disable)"

  # From here each kubectl call checks the proxy is still up (kill is a builtin) and connects
  # directly if not, so a dead proxy can't empty the rest of the bundle. Defined only now so the
  # `command -v kubectl` check above still sees the real binary.
  function kubectl() {
    if [[ -n "$PROXY_PID" ]] && ! kill -0 "$PROXY_PID" 2>/dev/null; then
      proxy-lost
    fi
    command kubectl "$@"
  }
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
  if [[ -n "$TMPDIR_BASE" && -d "$TMPDIR" && -n "$REAL_KUBECONFIG" ]]; then
    techo "Collected through kubectl proxy (its output: kubectl-proxy.log)"
    cp "$PROXY_DIR/proxy.log" "$TMPDIR/kubectl-proxy.log" 2>/dev/null
  fi
  [[ -n "$REAL_KUBECONFIG" ]] && export KUBECONFIG="$REAL_KUBECONFIG"
  rm -rf "$PROXY_DIR"
  PROXY_DIR=""
}

function timestamp() {
  date "+%Y-%m-%d %H:%M:%S"
}

function techo() {
  echo "$(timestamp): $*"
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

Exiting without creating an incomplete bundle.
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

Exiting without creating an incomplete bundle.
EOF
}

function validate-namespace-coverage() {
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
    cleanup
    exit 1
  fi

  if [[ ${#RBAC_FAILURES[@]} -gt 0 ]]; then
    rbac-error-message "${RBAC_FAILURES[*]}"
    cleanup
    exit 1
  fi

  if [[ ${#COLLECT_NAMESPACES[@]} -eq 0 ]]; then
    techo "ERROR: No namespaces available for collection after coverage validation."
    techo "Action: Verify cluster access and that at least one targeted namespace exists and is accessible."
    cleanup
    exit 1
  fi

  SYSTEM_NAMESPACES=("${COLLECT_NAMESPACES[@]}")
}

function setup() {
  TMPDIR_BASE=$(mktemp -d $MKTEMP_BASEDIR) || { techo 'Creating temporary directory failed, please check options'; exit 1; }
  techo "Created temporary directory: $TMPDIR_BASE"
  if [[ -z "${CLUSTER_NAME}" ]]; then
    CLUSTER_NAME="spectro-cluster"
  fi

  LOGNAME="${CLUSTER_NAME}-$(date +'%Y-%m-%d_%H_%M_%S')"
  TMPDIR="${TMPDIR_BASE}/${LOGNAME}"
  mkdir -p "$TMPDIR" || { techo "Failed to create temporary log directory $TMPLOG_DIR"; exit 1; }
  
  # Save original file descriptors before redirecting
  exec 3>&1 4>&2
  exec > >(tee -a "$TMPDIR/console.log") 2>&1
  techo "Collecting logs in $TMPDIR"
  techo "Support Bundle Version: $SB_VERSION" > "$TMPDIR/.support-bundle"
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
  
  tar -czf "${LOGNAME}.tar.gz" -C "$TMPDIR_BASE" "$LOGNAME" || {
    techo "Failed to create tar file"
  }

  techo "Logs are archived in ${LOGNAME}.tar.gz"
}

function cleanup() {
  rm -rf "$TMPDIR_BASE" > /dev/null 2>&1
}

function help() {
  echo "SpectroCloud Infrastructure support bundle collector
  Usage: support-bundle-infra.sh [ flags ]

  All flags are optional

  -d    Output directory for temporary storage and .tar.gz archive (ex: -d /var/tmp)
  -n    Additional namespaces to collect logs from. (ex: -n hello-universe,hello-world)
  -r    Additional namespace scoped resources to collect. (ex: -r certificates.cert-manager.io,clusterissuers.cert-manager.io)
  -R    Additional cluster scoped resources to collect. (ex: -R clusterissuers.cert-manager.io,clusterissuers.cert-manager.io)
  -P    Do not use kubectl proxy; every kubectl call connects to the API server directly.

  "


}

while getopts "d:n:r:R:Ph" opt; do
  case $opt in
  d)
    MKTEMP_BASEDIR="-p ${OPTARG}"
    techo "Using custom output directory: $MKTEMP_BASEDIR"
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

is-kubeconfig-set || { echo "KUBECONFIG is not set. Unable to collect Kubernetes logs."; cleanup; exit 1; }
# Stop the proxy however the script ends. Without job control a background process ignores
# Ctrl-C, so the proxy would otherwise outlive an interrupted run.
trap proxy-stop EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
proxy-start
spectro-k8s-defaults
setup
validate-namespace-coverage
k8s-resources
mongo-status
proxy-stop
if ! archive; then
  cleanup
  exit 1
fi
cleanup
