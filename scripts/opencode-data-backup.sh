#!/usr/bin/env bash
# Backup opencode persistent data (SQLite DB + config/credentials) before a
# version upgrade — especially the one-way v1 -> v2 migration.
#
# Usage:
#   scripts/opencode-data-backup.sh docker [output.tar.gz]
#   scripts/opencode-data-backup.sh k8s    [output.tar.gz]
#
# Default output: backups/opencode-data-<UTC timestamp>.tar.gz (repo root).
# The opencode workload is stopped/scaled to 0 for a consistent SQLite backup
# and restored to its previous state afterwards.
set -euo pipefail

MODE="${1:-}"
OUT="${2:-}"
if [[ "$MODE" != "docker" && "$MODE" != "k8s" ]]; then
  echo "Usage: $0 <docker|k8s> [output.tar.gz]" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -z "$OUT" ]]; then
  mkdir -p "$ROOT_DIR/backups"
  OUT="$ROOT_DIR/backups/opencode-data-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
fi
mkdir -p "$(dirname "$OUT")"
OUT_ABS="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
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

backup_docker() {
  local volume="${OPENCODE_VOLUME:-gross-view-infra_opencode_data}"
  local was_running=0
  if docker compose -f "$ROOT_DIR/docker-compose.yml" ps --status running --services 2>/dev/null | grep -qx opencode; then
    was_running=1
    docker compose -f "$ROOT_DIR/docker-compose.yml" stop opencode >/dev/null
  fi
  trap '[[ $was_running -eq 1 ]] && docker compose -f "$ROOT_DIR/docker-compose.yml" start opencode >/dev/null || true' EXIT
  local name
  name="$(basename "$OUT_ABS")"
  docker run --rm -v "$volume:/data:ro" -v "$(dirname "$OUT_ABS"):/backup" "$TAR_IMAGE" \
    sh -c 'tar czf "/backup/$1" -C /data .' _ "$name"
  if [[ -n "${SUDO_UID:-}" && -n "${SUDO_GID:-}" ]]; then
    chown "$SUDO_UID:$SUDO_GID" "$OUT_ABS" || true
  fi
  echo "Backup written: $OUT_ABS"
}

backup_k8s() {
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

  local pod="opencode-backup-$(date +%s)"
  local overrides
  overrides=$(cat <<JSON
{"apiVersion":"v1","spec":{"restartPolicy":"Never","containers":[{"name":"backup","image":"$image","command":["sh","-c","tar czf - -C /data ."],"volumeMounts":[{"name":"data","mountPath":"/data"}]}],"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"$pvc"}}]}}
JSON
)
  kubectl -n "$ns" run "$pod" --rm -i --restart=Never --image="$image" --overrides="$overrides" > "$OUT_ABS"
  echo "Backup written: $OUT_ABS"
}

if [[ "$MODE" == "docker" ]]; then
  backup_docker
else
  backup_k8s
fi
