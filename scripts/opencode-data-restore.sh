#!/usr/bin/env bash
# Restore opencode persistent data from a backup created by
# scripts/opencode-data-backup.sh. This overwrites the opencode data volume/PVC.
#
# Usage:
#   scripts/opencode-data-restore.sh docker <backup.tar.gz>
#   scripts/opencode-data-restore.sh k8s    <backup.tar.gz>
#
# The opencode workload is stopped/scaled to 0 during restore and restored to
# its previous state afterwards.
set -euo pipefail

MODE="${1:-}"
ARCHIVE="${2:-}"
if [[ "$MODE" != "docker" && "$MODE" != "k8s" || -z "$ARCHIVE" ]]; then
  echo "Usage: $0 <docker|k8s> <backup.tar.gz>" >&2
  exit 2
fi
if [[ ! -f "$ARCHIVE" ]]; then
  echo "ERROR: backup archive not found: $ARCHIVE" >&2
  exit 1
fi
ARCHIVE_ABS="$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")"
tar tzf "$ARCHIVE_ABS" >/dev/null || { echo "ERROR: invalid tar.gz archive: $ARCHIVE_ABS" >&2; exit 1; }

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAR_IMAGE="${TAR_IMAGE:-alpine:3.20}"

wait_no_pods() {
  local ns="$1" label="$2" timeout="${3:-120}" i=0
  while [[ "$(kubectl -n "$ns" get pods -l "$label" --no-headers 2>/dev/null | wc -l)" -gt 0 ]]; do
    i=$((i + 1))
    if (( i > timeout / 2 )); then
      echo "ERROR: pods with label $label in $ns did not terminate in ${timeout}s" >&2
      exit 1
    fi
    sleep 2
  done
}

restore_docker() {
  local volume="${OPENCODE_VOLUME:-gross-view-infra_opencode_data}"
  local was_running=0
  if docker compose -f "$ROOT_DIR/docker-compose.yml" ps --status running --services 2>/dev/null | grep -qx opencode; then
    was_running=1
    docker compose -f "$ROOT_DIR/docker-compose.yml" stop opencode >/dev/null
  fi
  trap '[[ $was_running -eq 1 ]] && docker compose -f "$ROOT_DIR/docker-compose.yml" start opencode >/dev/null || true' EXIT
  local name
  name="$(basename "$ARCHIVE_ABS")"
  docker run --rm -v "$volume:/data" -v "$(dirname "$ARCHIVE_ABS"):/backup:ro" "$TAR_IMAGE" \
    sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +; tar xzf "/backup/$1" -C /data' _ "$name"
  echo "Restored from: $ARCHIVE_ABS"
}

restore_k8s() {
  local ns="${NAMESPACE:-gross-view}"
  local pvc="${OPENCODE_PVC:-opencode-data}"
  local label="app.kubernetes.io/name=opencode"
  local image="${K8S_TAR_IMAGE:-dockerhub.timeweb.cloud/library/alpine:3.20}"
  local replicas
  replicas="$(kubectl -n "$ns" get deployment opencode -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 1)"
  [[ -z "$replicas" ]] && replicas=1
  kubectl -n "$ns" scale deployment/opencode --replicas=0 >/dev/null
  wait_no_pods "$ns" "$label" 120
  trap '[[ "$replicas" -gt 0 ]] && kubectl -n "$ns" scale deployment/opencode --replicas="$replicas" >/dev/null || true' EXIT

  local pod="opencode-restore-$(date +%s)"
  local overrides
  overrides=$(cat <<JSON
{"apiVersion":"v1","spec":{"restartPolicy":"Never","containers":[{"name":"restore","image":"$image","command":["sh","-c","find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +; tar xzf - -C /data"],"stdin":true,"volumeMounts":[{"name":"data","mountPath":"/data"}]}],"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"$pvc"}}]}}
JSON
)
  kubectl -n "$ns" run "$pod" --rm -i --restart=Never --image="$image" --overrides="$overrides" < "$ARCHIVE_ABS" >/dev/null
  echo "Restored from: $ARCHIVE_ABS"
}

if [[ "$MODE" == "docker" ]]; then
  restore_docker
else
  restore_k8s
fi
