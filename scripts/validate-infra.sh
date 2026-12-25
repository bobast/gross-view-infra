#!/usr/bin/env bash
# Offline validation for the gross-view infrastructure repository.
#
# Checks (no cluster or network required):
#   1. kustomize build of the root overlay and k8s/base (uses `kustomize build`
#      or falls back to `kubectl kustomize`);
#   2. `bash -n` on every shell script in the repository;
#   3. byte-identical embedded scripts/configs in the k8s ConfigMaps
#      (opencode + vault entrypoints, vault-config.hcl);
#   4. consistent LLM provider key sets across the Vault seed,
#      ESO ExternalSecret and opencode Deployment env;
#   5. rotate-llm-key.sh syntax and --help (no cluster required).
#
# Exits non-zero if any check fails.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FAILED=0
pass() { printf 'OK: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; FAILED=1; }
section() { printf '\n== %s ==\n' "$*"; }

# ---------------------------------------------------------------------------
# 1. Kustomize builds
# ---------------------------------------------------------------------------
section "Kustomize builds"

KUSTOMIZE_CMD=()
if command -v kustomize >/dev/null 2>&1; then
  KUSTOMIZE_CMD=(kustomize build)
elif command -v kubectl >/dev/null 2>&1; then
  KUSTOMIZE_CMD=(kubectl kustomize)
else
  fail "neither 'kustomize' nor 'kubectl' found in PATH — cannot run kustomize builds"
fi

if [[ ${#KUSTOMIZE_CMD[@]} -gt 0 ]]; then
  for overlay in "." "k8s/base"; do
    if "${KUSTOMIZE_CMD[@]}" "$ROOT/$overlay" >/dev/null; then
      pass "kustomize build ${overlay}"
    else
      fail "kustomize build ${overlay}"
    fi
  done
fi

# ---------------------------------------------------------------------------
# 2. Shell syntax (all *.sh in the repo, excluding .git)
# ---------------------------------------------------------------------------
section "Shell syntax (bash -n)"

sh_files=()
while IFS= read -r -d '' file; do
  sh_files+=("$file")
done < <(find "$ROOT" \( -path "$ROOT/.git" -prune \) -o \( -type f -name '*.sh' -print0 \) | sort -z)

if [[ ${#sh_files[@]} -eq 0 ]]; then
  fail "no *.sh files found under $ROOT"
fi

for file in "${sh_files[@]}"; do
  rel="${file#"$ROOT"/}"
  if bash -n "$file"; then
    pass "bash -n ${rel}"
  else
    fail "bash -n ${rel}"
  fi
done

# ---------------------------------------------------------------------------
# 3 + 4. ConfigMap byte identity and provider key-set consistency
# ---------------------------------------------------------------------------
section "Embedded ConfigMaps and provider key sets"

if ! command -v python3 >/dev/null 2>&1; then
  fail "python3 not found in PATH — cannot verify ConfigMap byte identity or provider key sets"
else
  if python3 - "$ROOT" <<'PY'
import json
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
errors = []


def report_ok(msg):
    print(f"OK: {msg}")


def report_fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    errors.append(msg)


def read_text(path):
    # Read bytes then decode so Python does not normalize CRLF/LF.
    return path.read_bytes().decode("utf-8")


def extract_configmap_block(cm_path, key):
    """Extract a YAML literal block scalar (key: |) as exact bytes."""
    text = read_text(cm_path)
    lines = text.splitlines(keepends=True)
    marker = re.compile(
        r"^  " + re.escape(key) + r": \|[ \t]*(?:#[^\r\n]*)?\r?\n$"
    )
    start = None
    for idx, line in enumerate(lines):
        if marker.match(line):
            start = idx + 1
            break
    if start is None:
        raise ValueError(f"literal block scalar '{key}' not found in {cm_path}")

    out = []
    for line in lines[start:]:
        if line.startswith("    "):
            out.append(line[4:])
        elif line.strip() == "":
            # Blank line inside a literal block (usually zero-indented).
            out.append(line)
        else:
            break
    return "".join(out).encode("utf-8")


# --- ConfigMap byte identity ------------------------------------------------
configmap_pairs = [
    (
        "opencode/entrypoint.sh",
        "k8s/base/opencode-entrypoint-configmap.yaml",
        "entrypoint.sh",
    ),
    (
        "vault/entrypoint.sh",
        "k8s/base/vault-entrypoint-configmap.yaml",
        "entrypoint.sh",
    ),
    (
        "vault/vault-config.hcl",
        "k8s/base/vault-entrypoint-configmap.yaml",
        "vault-config.hcl",
    ),
]

for src_rel, cm_rel, key in configmap_pairs:
    src_path = root / src_rel
    cm_path = root / cm_rel
    try:
        embedded = extract_configmap_block(cm_path, key)
        expected = src_path.read_bytes()
    except Exception as exc:  # noqa: BLE001 - report any extraction error
        report_fail(f"{cm_rel} ({key}) vs {src_rel}: {exc}")
        continue
    if embedded == expected:
        report_ok(f"{cm_rel} data.{key} is byte-identical to {src_rel}")
    else:
        report_fail(
            f"{cm_rel} data.{key} differs from {src_rel} "
            f"(embedded {len(embedded)} bytes, source {len(expected)} bytes)"
        )

# --- Provider key sets ------------------------------------------------------
PROVIDERS = {
    "anthropic",
    "deepseek",
    "google",
    "groq",
    "mistral",
    "openai",
    "openrouter",
    "xai",
}
EXPECTED_VAULT_KEYS = {f"{p}_api_key" for p in PROVIDERS}
EXPECTED_ENV_VARS = {f"{p.upper()}_API_KEY" for p in PROVIDERS}

# Vault seed (vault/entrypoint.sh, secret/gross-view heredoc)
vault_seed_keys = set()
try:
    vault_text = read_text(root / "vault/entrypoint.sh")
    seed_match = re.search(
        r"cat > \"\$SEED_FILE\" <<'SEED'\r?\n(.*?)\r?\nSEED\r?\n",
        vault_text,
        re.S,
    )
    if not seed_match:
        report_fail("vault/entrypoint.sh: gross-view SEED heredoc not found")
    else:
        seed = json.loads(seed_match.group(1))
        vault_seed_keys = {k for k in seed if k.endswith("_api_key")}
except Exception as exc:  # noqa: BLE001
    report_fail(f"vault/entrypoint.sh: cannot parse Vault seed ({exc})")

if vault_seed_keys == EXPECTED_VAULT_KEYS:
    report_ok(
        "vault/entrypoint.sh seeds all 8 provider keys: "
        + ", ".join(sorted(vault_seed_keys))
    )
else:
    report_fail(
        "vault/entrypoint.sh provider key set mismatch: "
        f"missing={sorted(EXPECTED_VAULT_KEYS - vault_seed_keys)} "
        f"unexpected={sorted(vault_seed_keys - EXPECTED_VAULT_KEYS)}"
    )

# ESO ExternalSecret
eso_secret_keys = set()
eso_provider_keys = set()
try:
    eso_text = read_text(root / "k8s/base/eso-externalsecret.yaml")
    entries = re.findall(
        r"-\s+secretKey:\s*([A-Za-z0-9_]+)\s*\r?\n"
        r"\s+remoteRef:\s*\r?\n"
        r"\s+key:\s*([^\s#]+)\s*\r?\n"
        r"\s+property:\s*([A-Za-z0-9_]+)",
        eso_text,
    )
    if not entries:
        report_fail("k8s/base/eso-externalsecret.yaml: no data entries parsed")
    for secret_key, remote_key, property_name in entries:
        if secret_key != property_name:
            report_fail(
                "k8s/base/eso-externalsecret.yaml: "
                f"secretKey {secret_key} != remoteRef.property {property_name}"
            )
        if remote_key != "gross-view":
            report_fail(
                "k8s/base/eso-externalsecret.yaml: "
                f"entry {secret_key} uses unexpected remoteRef.key {remote_key}"
            )
        eso_secret_keys.add(secret_key)
        if secret_key.endswith("_api_key"):
            eso_provider_keys.add(secret_key)
except Exception as exc:  # noqa: BLE001
    report_fail(f"k8s/base/eso-externalsecret.yaml: cannot parse ({exc})")

if eso_provider_keys == EXPECTED_VAULT_KEYS:
    report_ok(
        "k8s/base/eso-externalsecret.yaml syncs all 8 provider keys: "
        + ", ".join(sorted(eso_provider_keys))
    )
else:
    report_fail(
        "k8s/base/eso-externalsecret.yaml provider key set mismatch: "
        f"missing={sorted(EXPECTED_VAULT_KEYS - eso_provider_keys)} "
        f"unexpected={sorted(eso_provider_keys - EXPECTED_VAULT_KEYS)}"
    )

# opencode Deployment env
deploy_env_vars = set()
deploy_secret_keys = set()
try:
    deploy_text = read_text(root / "k8s/base/opencode-deployment.yaml")
    env_entries = re.findall(
        r"-\s+name:\s+([A-Z0-9_]+_API_KEY)\s*\r?\n"
        r"\s+valueFrom:\s*\{\s*secretKeyRef:\s*\{\s*name:\s*([^,\s}]+),\s*"
        r"key:\s*([^,\s}]+),\s*optional:\s*(true|false)\s*\}\s*\}",
        deploy_text,
    )
    if not env_entries:
        report_fail("k8s/base/opencode-deployment.yaml: no provider env entries parsed")
    for env_name, secret_name, secret_key, optional in env_entries:
        deploy_env_vars.add(env_name)
        deploy_secret_keys.add(secret_key)
        expected_env = secret_key.removesuffix("_api_key").upper() + "_API_KEY"
        if env_name != expected_env:
            report_fail(
                "k8s/base/opencode-deployment.yaml: "
                f"{env_name} does not match secret key {secret_key}"
            )
        if secret_name != "gross-view-secrets":
            report_fail(
                "k8s/base/opencode-deployment.yaml: "
                f"{env_name} references unexpected Secret {secret_name}"
            )
        if optional != "true":
            report_fail(
                "k8s/base/opencode-deployment.yaml: "
                f"{env_name} should stay optional: true during empty-key bootstrap"
            )
except Exception as exc:  # noqa: BLE001
    report_fail(f"k8s/base/opencode-deployment.yaml: cannot parse ({exc})")

if deploy_env_vars == EXPECTED_ENV_VARS and deploy_secret_keys == EXPECTED_VAULT_KEYS:
    report_ok(
        "k8s/base/opencode-deployment.yaml env references all 8 provider keys: "
        + ", ".join(sorted(deploy_env_vars))
    )
else:
    report_fail(
        "k8s/base/opencode-deployment.yaml provider env/secret key mismatch: "
        f"missing_env={sorted(EXPECTED_ENV_VARS - deploy_env_vars)} "
        f"unexpected_env={sorted(deploy_env_vars - EXPECTED_ENV_VARS)} "
        f"missing_secret_keys={sorted(EXPECTED_VAULT_KEYS - deploy_secret_keys)} "
        f"unexpected_secret_keys={sorted(deploy_secret_keys - EXPECTED_VAULT_KEYS)}"
    )

# Cross-check all three sets directly as well.
if vault_seed_keys == eso_provider_keys == deploy_secret_keys:
    report_ok(
        "provider key sets match across Vault seed, ESO ExternalSecret and "
        "opencode Deployment"
    )
else:
    report_fail(
        "provider key sets differ: "
        f"vault={sorted(vault_seed_keys)} "
        f"eso={sorted(eso_provider_keys)} "
        f"deployment={sorted(deploy_secret_keys)}"
    )

if errors:
    sys.exit(1)
PY
  then
    :
  else
    FAILED=1
  fi
fi

# ---------------------------------------------------------------------------
# 5. rotate-llm-key.sh offline syntax/help checks
# ---------------------------------------------------------------------------
section "rotate-llm-key.sh offline checks"

rotate_script="$ROOT/scripts/rotate-llm-key.sh"
if bash -n "$rotate_script"; then
  pass "bash -n scripts/rotate-llm-key.sh"
else
  fail "bash -n scripts/rotate-llm-key.sh"
fi

if help_out="$("$rotate_script" --help 2>&1)"; then
  if grep -q -- '--check' <<<"$help_out" \
    && grep -q -- '--list' <<<"$help_out" \
    && grep -q 'rotate-llm-key.sh <provider>' <<<"$help_out"; then
    pass "scripts/rotate-llm-key.sh --help documents usage, --list and --check"
  else
    fail "scripts/rotate-llm-key.sh --help is missing expected usage/flags"
  fi
else
  fail "scripts/rotate-llm-key.sh --help failed"
fi

# ---------------------------------------------------------------------------
# Result
# ---------------------------------------------------------------------------
if [[ "$FAILED" -ne 0 ]]; then
  printf '\nValidation FAILED.\n' >&2
  exit 1
fi
printf '\nAll offline validation checks passed.\n'
