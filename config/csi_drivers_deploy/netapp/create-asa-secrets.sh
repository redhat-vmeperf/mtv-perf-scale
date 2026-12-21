#!/bin/bash
# Create Trident CSI secret + MTV ontap offload secret for NetApp ASA.
# Usage:
#   bws run -- ./create-asa-secrets.sh
#
# Requires BWS env:
#   STORAGE_NETAPP_ASA_MGMT_IP
#   STORAGE_NETAPP_ASA_USER
#   STORAGE_NETAPP_ASA_PW
#
# Required:
#   ONTAP_SVM   # must match TridentBackendConfig spec.svm
#
# IMPORTANT: do NOT use --dry-run -o json | oc apply — passwords with
# special characters break YAML/JSON parsing.

set -euo pipefail

: "${STORAGE_NETAPP_ASA_MGMT_IP:?Set STORAGE_NETAPP_ASA_MGMT_IP (e.g. via bws run)}"
: "${STORAGE_NETAPP_ASA_USER:?Set STORAGE_NETAPP_ASA_USER}"
: "${STORAGE_NETAPP_ASA_PW:?Set STORAGE_NETAPP_ASA_PW}"
: "${ONTAP_SVM:?Set ONTAP_SVM (must match TBC spec.svm)}"

echo "=== Trident CSI secret (ns trident) ==="
oc delete secret netapp-backend-secret -n trident --ignore-not-found
oc create secret generic netapp-backend-secret -n trident \
  --from-literal=username="${STORAGE_NETAPP_ASA_USER}" \
  --from-literal=password="${STORAGE_NETAPP_ASA_PW}"
echo "CSI secret OK"

echo "=== MTV offload secret ontap (ns openshift-mtv) ==="
oc delete secret ontap -n openshift-mtv --ignore-not-found
oc create secret generic ontap -n openshift-mtv \
  --from-literal=STORAGE_HOSTNAME="${STORAGE_NETAPP_ASA_MGMT_IP}" \
  --from-literal=STORAGE_USERNAME="${STORAGE_NETAPP_ASA_USER}" \
  --from-literal=STORAGE_PASSWORD="${STORAGE_NETAPP_ASA_PW}" \
  --from-literal=ONTAP_SVM="${ONTAP_SVM}"
echo "MTV ontap secret OK (SVM=${ONTAP_SVM} host=${STORAGE_NETAPP_ASA_MGMT_IP})"

echo "=== lengths (not values) ==="
oc get secret netapp-backend-secret -n trident -o go-template='CSI {{range $k,$v := .data}}{{$k}}={{len $v}} {{end}}{{"\n"}}'
oc get secret ontap -n openshift-mtv -o go-template='MTV {{range $k,$v := .data}}{{$k}}={{len $v}} {{end}}{{"\n"}}'
echo DONE
