#!/bin/bash
# Create Portworx FlashArray secret + MTV Pure offload secret.
# Usage:
#   bws run -- ./create-pure-secrets.sh
#
# Requires BWS (or exported) env:
#   STORAGE_PURE_MGMT_IP     # host/FQDN only — no https:// (Portworx adds it)
#   STORAGE_PURE_API_TOKEN   # FlashArray API token (BWS)
#
# Optional (also stuffed into MTV secret when set):
#   STORAGE_PURE_USER / STORAGE_PURE_PW
#
# Optional MTV Portworx post-hook fields:
#   PURE_CLUSTER_PREFIX   # e.g. px_<first8 of StorageCluster UID>
#   PXD_STORAGE_CLASS     # default: pure-perf-iscsi
#
# New-cluster order (chicken/egg):
#   1) This script creates CSI secret (px-pure-secret) always.
#   2) Apply 04-StorageCluster — needs px-pure-secret first.
#   3) Re-run this script once StorageCluster has clusterUid — creates MTV secret.
#   Or set PURE_CLUSTER_PREFIX=px_<8chars> to create MTV on first run.
#
# IMPORTANT: do NOT use --dry-run -o json | oc apply — special chars break parsing.

set -euo pipefail

: "${STORAGE_PURE_MGMT_IP:?Set STORAGE_PURE_MGMT_IP (e.g. via bws run)}"
: "${STORAGE_PURE_API_TOKEN:?Set STORAGE_PURE_API_TOKEN (FlashArray API token)}"

# Strip accidental scheme — Portworx / MTV expect host only
STORAGE_PURE_MGMT_IP="${STORAGE_PURE_MGMT_IP#https://}"
STORAGE_PURE_MGMT_IP="${STORAGE_PURE_MGMT_IP#http://}"
STORAGE_PURE_MGMT_IP="${STORAGE_PURE_MGMT_IP%%/*}"

PXD_STORAGE_CLASS="${PXD_STORAGE_CLASS:-pure-perf-iscsi}"
MTV_SECRET_NAME="${MTV_SECRET_NAME:-pure}"

TMP_JSON="$(mktemp)"
trap 'rm -f "$TMP_JSON"' EXIT

cat >"$TMP_JSON" <<EOF
{
  "FlashArrays": [
    {
      "MgmtEndPoint": "${STORAGE_PURE_MGMT_IP}",
      "APIToken": "${STORAGE_PURE_API_TOKEN}"
    }
  ]
}
EOF

echo "=== Portworx CSI secret px-pure-secret (ns portworx) ==="
oc delete secret px-pure-secret -n portworx --ignore-not-found
oc create secret generic px-pure-secret -n portworx --from-file=pure.json="$TMP_JSON"
echo "CSI px-pure-secret OK (MgmtEndPoint=${STORAGE_PURE_MGMT_IP})"

# Resolve PURE_CLUSTER_PREFIX for MTV secret (required by Pure populator)
if [[ -z "${PURE_CLUSTER_PREFIX:-}" ]]; then
  _uid8="$(oc get storagecluster -n portworx -o jsonpath='{.items[0].status.clusterUid}' 2>/dev/null | head -c 8 || true)"
  if [[ -n "${_uid8}" ]]; then
    PURE_CLUSTER_PREFIX="px_${_uid8}"
  fi
fi

if [[ -z "${PURE_CLUSTER_PREFIX:-}" ]]; then
  echo "=== MTV secret SKIPPED ===" >&2
  echo "PURE_CLUSTER_PREFIX not set and StorageCluster has no clusterUid yet." >&2
  echo "Apply 04-StorageCluster_px-csi.yaml, wait until Ready, then re-run:" >&2
  echo "  bws run -- ./create-pure-secrets.sh" >&2
  echo "Or: PURE_CLUSTER_PREFIX=px_<first8uid> bws run -- ./create-pure-secrets.sh" >&2
  echo DONE
  exit 0
fi

echo "=== MTV offload secret ${MTV_SECRET_NAME} (ns openshift-mtv) ==="
oc delete secret "${MTV_SECRET_NAME}" -n openshift-mtv --ignore-not-found

MTV_ARGS=(
  --from-literal=STORAGE_HOSTNAME="${STORAGE_PURE_MGMT_IP}"
  --from-literal=STORAGE_TOKEN="${STORAGE_PURE_API_TOKEN}"
  --from-literal=STORAGE_SKIP_SSL_VERIFICATION="true"
  --from-literal=PXD_STORAGE_CLASS="${PXD_STORAGE_CLASS}"
  --from-literal=PURE_CLUSTER_PREFIX="${PURE_CLUSTER_PREFIX}"
)

# Optional username/password (in addition to token) if set
if [[ -n "${STORAGE_PURE_USER:-}" && -n "${STORAGE_PURE_PW:-}" ]]; then
  MTV_ARGS+=(
    --from-literal=STORAGE_USERNAME="${STORAGE_PURE_USER}"
    --from-literal=STORAGE_PASSWORD="${STORAGE_PURE_PW}"
  )
fi

oc create secret generic "${MTV_SECRET_NAME}" -n openshift-mtv "${MTV_ARGS[@]}"
echo "MTV secret OK (name=${MTV_SECRET_NAME} host=${STORAGE_PURE_MGMT_IP} sc=${PXD_STORAGE_CLASS} prefix=${PURE_CLUSTER_PREFIX})"

echo "=== lengths (not values) ==="
oc get secret px-pure-secret -n portworx -o go-template='CSI {{range $k,$v := .data}}{{$k}}={{len $v}} {{end}}{{"\n"}}'
oc get secret "${MTV_SECRET_NAME}" -n openshift-mtv -o go-template='MTV {{range $k,$v := .data}}{{$k}}={{len $v}} {{end}}{{"\n"}}'
echo DONE
