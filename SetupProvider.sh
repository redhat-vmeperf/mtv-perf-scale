#!/bin/bash

#set -x
source "/home/$USER/MTV/.current_scenario_vars.txt"

ClusterLogin()
{
  export KUBECONFIG="${KUBECONFIG:-/home/$USER/clusterconfigs/auth/kubeconfig}"
  oc login -u kubeadmin -p $(cat "${KUBECONFIG%/*}/kubeadmin-password") -n $SourceMTVns
}

CheckProviderStatus()
{
  echo $(oc get providers $provider_name -n$SourceMTVns -o jsonpath="{.status.phase}")
}


CreateSourceProvider()
{
  # Toehold: omit vddkInitImage so MTV falls back to copy-appliance (no VDDK/NFC image).
  # VDDK/NFC: set vddkInitImage from VDDKURL (VDDK_IMAGE_8 or NFC_IMAGE).
  local settings_yaml
  if [[ "$method" == "toehold" || -z "${VDDKURL}" ]]; then
    settings_yaml=$(cat <<'EOF'
    sdkEndpoint: vcenter
EOF
)
  else
    settings_yaml=$(cat <<EOF
    sdkEndpoint: vcenter
    # VDDKURL from tests.yaml: VDDK_IMAGE_8 (method=vddk) or NFC_IMAGE (method=nfc)
    # (do not expand image env vars in this comment — trailing newlines break YAML)
    vddkInitImage: ${VDDKURL}
EOF
)
  fi

cat > $TempFolder/$YMLsFolder/CreateSourceProvider.yaml << __EOF__
apiVersion: forklift.konveyor.io/v1beta1
kind: Provider
metadata:
  name: ${provider_name}
  namespace: ${SourceMTVns}
spec:
  type: vsphere
  url: ${provider_url}
  settings:
${settings_yaml}
  secret:
    name: ${ProviderSecretName}
    namespace: ${SourceMTVns}
__EOF__

oc apply -f $TempFolder/$YMLsFolder/CreateSourceProvider.yaml

# oc apply does not remove a previously set vddkInitImage — clear it for Toehold.
if [[ "$method" == "toehold" || -z "${VDDKURL}" ]]; then
  echo "Removing provider vddkInitImage (Toehold / no transfer image)..."
  oc patch provider "$provider_name" -n "$SourceMTVns" --type=json \
    -p='[{"op":"remove","path":"/spec/settings/vddkInitImage"}]' 2>/dev/null \
    || echo "vddkInitImage not set on provider (ok)"
fi

# Patch based on aio_enable
if [ "$aio_enable" = true ]; then
  echo "Patching provider to enable useVddkAioOptimization..."

  oc patch provider "$provider_name" -n "$SourceMTVns" --type='json' -p='[
    {
      "op": "add",
      "path": "/spec/settings/useVddkAioOptimization",
      "value": "true"
    }
  ]'
  # AIO patch triggers a provider re-sync which clears the VM inventory temporarily.
  # Without this wait, the VM list fetch below returns empty and the script exits.
  echo "Waiting 30s for provider inventory to re-sync after AIO patch..."
  sleep 30
else
  echo "Removing useVddkAioOptimization from provider if exists..."

  oc patch provider "$provider_name" -n "$SourceMTVns" --type='json' -p='[
    {
      "op": "remove",
      "path": "/spec/settings/useVddkAioOptimization"
    }
  ]' 2>/dev/null || echo "useVddkAioOptimization not set, no need to remove."
fi
}

CreateProviderSecret()
{
cat > $TempFolder/$YMLsFolder/CreateProviderSecret.yaml << __EOF__
apiVersion: v1
kind: Secret
metadata:
  name: ${ProviderSecretName}
  namespace: ${SourceMTVns}
  labels:
    createdForProviderType: vsphere
    createdForResourceType: providers
type: Opaque
data:
  insecureSkipVerify: dHJ1ZQ==
  password: $(echo -n "${vsphere_pw}" | base64)
  url: $(echo -n $provider_url | base64)
  user: $(echo -n "${vsphere_user}" | base64)
__EOF__

oc apply -f $TempFolder/$YMLsFolder/CreateProviderSecret.yaml
}

# Read RELATED image from forklift-operator deployment env (stock MTV build).
_forklift_operator_image()
{
  local key="$1"
  oc set env deployment/forklift-operator -n "$SourceMTVns" --list 2>/dev/null \
    | awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }'
}

# Remove ForkliftController image fields one path at a time.
# A single JSON Patch with multiple "remove" ops is atomic: if any path is already
# unset (common after stock NFC left only vddk_image), the whole patch fails and
# leftovers like go-nfc stick — breaking NFC→VDDK switches.
_forklift_clear_image_fields()
{
  local path
  for path in "$@"; do
    oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=json \
      -p="[{\"op\":\"remove\",\"path\":\"${path}\"}]" 2>/dev/null || true
  done
}

# Align ForkliftController images with transfer method.
#   method=vddk (+ optional StorageOffload) → clear overlays; stock from operator CSV (optional STOCK_*)
#   method=nfc                              → clear overlays; stock from operator + vddk_image=go-nfc
#   method=toehold                          → clear overlays; stock from operator + feature_copy_appliance
# Provider vddkInitImage is set separately from VDDKURL (VDDK_IMAGE_8 or NFC_IMAGE; empty for toehold).
# Do NOT pin Belay quay nfc-0.1.1-1 overlays on modern MTV (5-0-0-22+ / 5-0-1-x): that hides
# CSV fixes (e.g. warm NFC snapshot id). Opt-in legacy: NFC_USE_BELAY_IMAGES=1.
# Do NOT re-pin controller/virt-v2v/deep from RELATED env after clearing — that drifts on CSV upgrade.
ApplyTransferStackImages()
{
  local offload="${StorageOffload:-false}"
  local mode="$method"
  if [[ "$offload" == "true" ]]; then
    mode="${method}+offload"
  fi

  echo "------------------------------------------------------------------------------------"
  echo "Transfer stack: mode=${mode}"
  echo "  provider vddkInitImage (transfer): ${VDDKURL:-<empty>}"
  echo "  StorageOffload: ${offload}"
  echo "------------------------------------------------------------------------------------"

  if [[ "$offload" == "true" && "$method" == "nfc" ]]; then
    echo "ERROR: StorageOffload=true is not supported with method=nfc (use method=vddk for offload)" >&2
    exit 1
  fi
  if [[ "$offload" == "true" && "$method" == "toehold" ]]; then
    echo "ERROR: StorageOffload=true is not supported with method=toehold (use method=vddk for offload)" >&2
    exit 1
  fi

  local controller_img virt_v2v_img virt_v2v_xfs_img deep_img deep_xfs_img vddk_img
  local patch_json

  case "$method" in
    vddk|toehold)
      # VDDK / VDDK+offload / Toehold: drop Belay/NFC pins and leave stock MTV images to the
      # operator CSV (no re-pin from RELATED env — that drifts on upgrade).
      # Optional STOCK_* env (or the known-unpullable digest workaround below) may pin explicitly.
      # Valid VDDK cycles need a pullable virt-v2v-rhel10 that supports --no-fstrim.
      echo "Clearing ForkliftController image overrides (remove NFC Belay leftovers)..."
      _forklift_clear_image_fields \
        /spec/controller_image_fqin \
        /spec/virt_v2v_image_fqin \
        /spec/virt_v2v_image_xfs_fqin \
        /spec/deep_inspection_image_fqin \
        /spec/deep_inspection_image_xfs_fqin \
        /spec/vddk_image

      controller_img="${STOCK_CONTROLLER_IMAGE:-}"
      virt_v2v_img="${STOCK_VIRT_V2V_IMAGE:-}"
      virt_v2v_xfs_img="${STOCK_VIRT_V2V_IMAGE_XFS:-}"
      deep_img="${STOCK_DEEP_INSPECTION_IMAGE:-}"
      deep_xfs_img="${STOCK_DEEP_INSPECTION_IMAGE_XFS:-}"

      # Known-unpullable RELATED digest: pin the last known-good mtv-candidate set when STOCK_* unset.
      if [[ -z "$virt_v2v_img" ]]; then
        _op_virt_v2v="$(_forklift_operator_image VIRT_V2V_IMAGE)"
        if [[ "$_op_virt_v2v" == *sha256:6083469c8af13cbeacb4dec3a34535ad6bd4d82b89c04f04dcb264974c06bb61* ]]; then
          echo "WARN: forklift-operator VIRT_V2V_IMAGE is unpullable on this cluster:"
          echo "  $_op_virt_v2v"
          echo "Pinning known-good mtv-candidate images (rhel10 + --no-fstrim). Override with STOCK_*."
          controller_img="${STOCK_CONTROLLER_IMAGE:-registry.redhat.io/mtv-candidate/mtv-controller-rhel9@sha256:a7d03876c3cda77dd7ada5278d3e59224c57eb0f68b7f470848965c0f4174118}"
          virt_v2v_img="${STOCK_VIRT_V2V_IMAGE:-registry.redhat.io/mtv-candidate/mtv-virt-v2v-rhel10@sha256:5ee87b3a958268a30578ff50ef763cf18aa6d48c00bc892dab4c85972ff29cb7}"
          virt_v2v_xfs_img="${STOCK_VIRT_V2V_IMAGE_XFS:-registry.redhat.io/mtv-candidate/mtv-virt-v2v-rhel9@sha256:cabd2b27bb86ff9dcc70b8b97ac4ace1b10d3dc5c40dff6d54fb98ca6d7d8233}"
          deep_img="${STOCK_DEEP_INSPECTION_IMAGE:-registry.redhat.io/mtv-candidate/mtv-deep-inspection-rhel10@sha256:616707c96bde12ae9642437c4d64611ef8b3436674038b7394377b3dced503cf}"
          deep_xfs_img="${STOCK_DEEP_INSPECTION_IMAGE_XFS:-registry.redhat.io/mtv-candidate/mtv-deep-inspection-rhel9@sha256:9421f7cb5a508cdb800144126486460d5dc8b9bca2e0850593458e5363ec4574}"
        fi
      fi

      if [[ -n "$controller_img$virt_v2v_img$virt_v2v_xfs_img$deep_img$deep_xfs_img" ]]; then
        echo "Applying explicit ForkliftController image pins..."
        echo "  controller:     ${controller_img:-<unset>}"
        echo "  virt_v2v:       ${virt_v2v_img:-<unset>}"
        echo "  virt_v2v_xfs:   ${virt_v2v_xfs_img:-<unset>}"
        echo "  deep_inspection:${deep_img:-<unset>}"
        echo "  deep_xfs:       ${deep_xfs_img:-<unset>}"
        patch_json=$(CONTROLLER_IMG="$controller_img" VIRT_V2V_IMG="$virt_v2v_img" VIRT_V2V_XFS_IMG="$virt_v2v_xfs_img" \
          DEEP_IMG="$deep_img" DEEP_XFS_IMG="$deep_xfs_img" python3 - <<'PY'
import json, os
spec = {}
for env_key, field in (
    ("CONTROLLER_IMG", "controller_image_fqin"),
    ("VIRT_V2V_IMG", "virt_v2v_image_fqin"),
    ("VIRT_V2V_XFS_IMG", "virt_v2v_image_xfs_fqin"),
    ("DEEP_IMG", "deep_inspection_image_fqin"),
    ("DEEP_XFS_IMG", "deep_inspection_image_xfs_fqin"),
):
    val = os.environ.get(env_key) or ""
    if val:
        spec[field] = val
print(json.dumps({"spec": spec}))
PY
)
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
      else
        echo "Leaving controller/virt-v2v/deep images unset (stock MTV from operator CSV)."
      fi

      if [[ "$method" == "toehold" ]]; then
        echo "Enabling ForkliftController feature_copy_appliance (Toehold)..."
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge \
          -p '{"spec":{"feature_copy_appliance":"true"}}'
        echo "Clearing forklift-controller-config VDDK_IMAGE (Toehold needs no transfer image)"
        oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
          -p '{"data":{"VDDK_IMAGE":""}}'
      else
        echo "Disabling ForkliftController feature_copy_appliance (VDDK path)..."
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge \
          -p '{"spec":{"feature_copy_appliance":"false"}}' 2>/dev/null || true
        # Must set CR.spec.vddk_image to VDDKURL (not only clear it): after NFC the operator
        # keeps an explicit deploy env VDDK_IMAGE=go-nfc; remove alone leaves that sticky.
        # CM alone is not enough — explicit container env overrides envFrom.
        echo "Setting ForkliftController vddk_image (VDDK transfer) -> ${VDDKURL}"
        patch_json=$(VDDK="$VDDKURL" python3 - <<'PY'
import json, os
print(json.dumps({"spec": {"vddk_image": os.environ["VDDK"]}}))
PY
)
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
        echo "Setting forklift-controller-config VDDK_IMAGE -> ${VDDKURL}"
        oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
          -p "{\"data\":{\"VDDK_IMAGE\":\"${VDDKURL}\"}}"
      fi
      ;;
    nfc)
      # Transfer image for NFC (provider + controller CM). Provider still uses VDDKURL=${NFC_IMAGE}.
      : "${NFC_CONTROLLER_VDDK_IMAGE:=${VDDKURL}}"

      if [[ "${NFC_USE_BELAY_IMAGES:-0}" == "1" ]]; then
        # Legacy Belay overlays (pre stock-MTV NFC). Hides CSV fixes — opt-in only.
        : "${NFC_FORKLIFT_TAG:=nfc-0.1.1-1}"
        : "${NFC_CONTROLLER_IMAGE:=quay.io/openshift-cnv/forklift-controller:${NFC_FORKLIFT_TAG}}"
        : "${NFC_VIRT_V2V_IMAGE:=quay.io/openshift-cnv/forklift-virt-v2:${NFC_FORKLIFT_TAG}}"
        : "${NFC_VIRT_V2V_IMAGE_XFS:=quay.io/openshift-cnv/forklift-virt-v2:${NFC_FORKLIFT_TAG}}"
        : "${NFC_DEEP_INSPECTION_IMAGE:=quay.io/openshift-cnv/forklift-deep-inspection:${NFC_FORKLIFT_TAG}}"
        : "${NFC_DEEP_INSPECTION_IMAGE_XFS:=quay.io/openshift-cnv/forklift-deep-inspection:${NFC_FORKLIFT_TAG}}"

        echo "Applying Belay NFC ForkliftController images (NFC_USE_BELAY_IMAGES=1)..."
        echo "  controller:     $NFC_CONTROLLER_IMAGE"
        echo "  virt_v2v:       $NFC_VIRT_V2V_IMAGE"
        echo "  virt_v2v_xfs:   $NFC_VIRT_V2V_IMAGE_XFS"
        echo "  deep_inspection:$NFC_DEEP_INSPECTION_IMAGE"
        echo "  deep_xfs:       $NFC_DEEP_INSPECTION_IMAGE_XFS"
        echo "  vddk_image:     $NFC_CONTROLLER_VDDK_IMAGE"

        patch_json=$(CTRL="$NFC_CONTROLLER_IMAGE" V2V="$NFC_VIRT_V2V_IMAGE" V2VX="$NFC_VIRT_V2V_IMAGE_XFS" \
          DEEP="$NFC_DEEP_INSPECTION_IMAGE" DEEPX="$NFC_DEEP_INSPECTION_IMAGE_XFS" VDDK="$NFC_CONTROLLER_VDDK_IMAGE" \
          python3 - <<'PY'
import json, os
print(json.dumps({"spec": {
  "controller_image_fqin": os.environ["CTRL"],
  "virt_v2v_image_fqin": os.environ["V2V"],
  "virt_v2v_image_xfs_fqin": os.environ["V2VX"],
  "deep_inspection_image_fqin": os.environ["DEEP"],
  "deep_inspection_image_xfs_fqin": os.environ["DEEPX"],
  "vddk_image": os.environ["VDDK"],
}}))
PY
)
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
      else
        # Modern MTV: leave CSV/operator images unset (track upgrades) + go-nfc as
        # transfer image only. Do NOT re-pin controller/virt-v2v/deep from RELATED env —
        # that drifts from CSV updates. Optional STOCK_* env still allows an explicit pin.
        echo "Clearing ForkliftController Belay/NFC image overlays (use stock MTV from operator)..."
        _forklift_clear_image_fields \
          /spec/controller_image_fqin \
          /spec/virt_v2v_image_fqin \
          /spec/virt_v2v_image_xfs_fqin \
          /spec/deep_inspection_image_fqin \
          /spec/deep_inspection_image_xfs_fqin

        if [[ -n "${STOCK_CONTROLLER_IMAGE:-}${STOCK_VIRT_V2V_IMAGE:-}${STOCK_VIRT_V2V_IMAGE_XFS:-}${STOCK_DEEP_INSPECTION_IMAGE:-}${STOCK_DEEP_INSPECTION_IMAGE_XFS:-}" ]]; then
          echo "Applying optional STOCK_* ForkliftController image pins for NFC..."
          patch_json=$(CTRL="${STOCK_CONTROLLER_IMAGE:-}" V2V="${STOCK_VIRT_V2V_IMAGE:-}" V2VX="${STOCK_VIRT_V2V_IMAGE_XFS:-}" \
            DEEP="${STOCK_DEEP_INSPECTION_IMAGE:-}" DEEPX="${STOCK_DEEP_INSPECTION_IMAGE_XFS:-}" python3 - <<'PY'
import json, os
spec = {}
for env_key, field in (
    ("CTRL", "controller_image_fqin"),
    ("V2V", "virt_v2v_image_fqin"),
    ("V2VX", "virt_v2v_image_xfs_fqin"),
    ("DEEP", "deep_inspection_image_fqin"),
    ("DEEPX", "deep_inspection_image_xfs_fqin"),
):
    val = os.environ.get(env_key) or ""
    if val:
        spec[field] = val
print(json.dumps({"spec": spec}))
PY
)
          oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
        else
          echo "Leaving controller/virt-v2v/deep images unset (stock MTV from operator CSV)."
        fi

        echo "Setting ForkliftController vddk_image (NFC transfer=go-nfc): $NFC_CONTROLLER_VDDK_IMAGE"
        patch_json=$(VDDK="$NFC_CONTROLLER_VDDK_IMAGE" python3 - <<'PY'
import json, os
print(json.dumps({"spec": {"vddk_image": os.environ["VDDK"]}}))
PY
)
        oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
      fi

      echo "Disabling ForkliftController feature_copy_appliance (NFC path)..."
      oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge \
        -p '{"spec":{"feature_copy_appliance":"false"}}' 2>/dev/null || true
      echo "Setting forklift-controller-config VDDK_IMAGE -> ${NFC_CONTROLLER_VDDK_IMAGE}"
      oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
        -p "{\"data\":{\"VDDK_IMAGE\":\"${NFC_CONTROLLER_VDDK_IMAGE}\"}}"
      ;;
  esac

  echo "Waiting for forklift-controller rollout after image switch..."
  oc rollout restart deployment/forklift-controller -n "$SourceMTVns" 2>/dev/null || true
  oc rollout status deployment/forklift-controller -n "$SourceMTVns" --timeout=180s || true

  # Desired ConfigMap / podenv VDDK_IMAGE for this method.
  # NFC→VDDK: Belay leftovers (or a late reconcile) can rewrite CM back to go-nfc after
  # the first patch; envFrom is fixed at pod start, so we must re-patch + re-roll until
  # both CM and running controller podenv match before SetupProvider continues.
  # Toehold: empty string (no transfer image).
  local cm_vddk="${VDDKURL}"
  [[ "$method" == "nfc" ]] && cm_vddk="${NFC_CONTROLLER_VDDK_IMAGE:-$VDDKURL}"
  [[ "$method" == "toehold" ]] && cm_vddk=""
  EnsureControllerVddkImage "$cm_vddk" || exit 1
}
# Patch forklift-controller-config VDDK_IMAGE and verify every Running controller pod
# has the same value via printenv. Re-roll as needed (max ~2 minutes).
EnsureControllerVddkImage()
{
  local want="$1"
  local max_attempts=12
  local attempt cm_now pod podenv all_ok pod_count

  for ((attempt=1; attempt<=max_attempts; attempt++)); do
    echo "EnsureControllerVddkImage attempt ${attempt}/${max_attempts}: want=${want}"
    oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
      -p "{\"data\":{\"VDDK_IMAGE\":\"${want}\"}}" >/dev/null
    cm_now=$(oc get cm forklift-controller-config -n "$SourceMTVns" -o jsonpath='{.data.VDDK_IMAGE}' 2>/dev/null || true)
    echo "  cm.VDDK_IMAGE=${cm_now}"

    all_ok=1
    pod_count=0
    if [[ "$cm_now" != "$want" ]]; then
      all_ok=0
    fi

    while read -r pod; do
      [[ -z "$pod" ]] && continue
      pod_count=$((pod_count + 1))
      podenv=$(oc exec -n "$SourceMTVns" "$pod" -c main -- printenv VDDK_IMAGE 2>/dev/null || true)
      echo "  pod/${pod} VDDK_IMAGE=${podenv}"
      if [[ "$podenv" != "$want" ]]; then
        all_ok=0
      fi
    done < <(oc get pods -n "$SourceMTVns" --no-headers 2>/dev/null \
      | awk '/^forklift-controller-/ && /Running/ {print $1}')

    if [[ "$pod_count" -lt 1 ]]; then
      echo "  no Running forklift-controller pods yet"
      all_ok=0
    fi

    if [[ "$all_ok" -eq 1 ]]; then
      echo "EnsureControllerVddkImage: CM + controller podenv match (${want})"
      return 0
    fi

    echo "  mismatch — re-patch CM and restart forklift-controller"
    oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
      -p "{\"data\":{\"VDDK_IMAGE\":\"${want}\"}}" >/dev/null
    oc rollout restart deployment/forklift-controller -n "$SourceMTVns" 2>/dev/null || true
    oc rollout status deployment/forklift-controller -n "$SourceMTVns" --timeout=180s || true
    sleep 5
  done

  echo "ERROR: forklift-controller-config / podenv VDDK_IMAGE did not settle on ${want}" >&2
  echo "  cm=$(oc get cm forklift-controller-config -n "$SourceMTVns" -o jsonpath='{.data.VDDK_IMAGE}' 2>/dev/null)" >&2
  return 1
}

# Resolve datastore + network names from the first inventory VM matching VMsPrefix.
# Used so Toehold CopyApplianceTemplate follows FC vs iSCSI source placement.
ResolveCopyAppliancePlacementFromSourceVM()
{
  local prefix raw_vms vm_json ds_id net_id ds_name net_name
  prefix="${VMsPrefix%%|*}"
  prefix="${prefix%%[[:space:]]*}"
  if [[ -z "$prefix" ]]; then
    echo "ERROR: VMsPrefix is empty; cannot resolve CopyAppliance datastore/network" >&2
    return 1
  fi
  if [[ -z "${TOKEN:-}" || -z "${ForkliftInventoryHost:-}" || -z "${ClusterID:-}" ]]; then
    echo "ERROR: inventory TOKEN/ForkliftInventoryHost/ClusterID required before ResolveCopyAppliancePlacementFromSourceVM" >&2
    return 1
  fi

  echo "Resolving CopyAppliance placement from source VMsPrefix='${prefix}' ..."
  raw_vms=$(curl -sk -H "Authorization: Bearer $TOKEN" \
    "https://${ForkliftInventoryHost}/providers/vsphere/${ClusterID}/vms" 2>/dev/null || true)
  vm_json=$(printf '%s' "$raw_vms" | jq -c --arg p "$prefix" '
    [.[] | select((.name // "") | startswith($p))] | .[0] // empty
  ')
  if [[ -z "$vm_json" || "$vm_json" == "null" ]]; then
    echo "ERROR: no inventory VM found with prefix '${prefix}'" >&2
    return 1
  fi

  ds_id=$(printf '%s' "$vm_json" | jq -r '.disks[0].datastore.id // empty')
  net_id=$(printf '%s' "$vm_json" | jq -r '.networks[0].id // empty')
  echo "  source VM: $(printf '%s' "$vm_json" | jq -r '.name')"

  if [[ -z "${CopyApplianceDatastore:-}" ]]; then
    if [[ -z "$ds_id" ]]; then
      echo "ERROR: source VM has no disk datastore id" >&2
      return 1
    fi
    ds_name=$(curl -sk -H "Authorization: Bearer $TOKEN" \
      "https://${ForkliftInventoryHost}/providers/vsphere/${ClusterID}/datastores/${ds_id}" \
      2>/dev/null | jq -r '.name // empty')
    if [[ -z "$ds_name" ]]; then
      echo "ERROR: could not resolve datastore name for ${ds_id}" >&2
      return 1
    fi
    CopyApplianceDatastore="$ds_name"
    echo "  datastore from source: ${CopyApplianceDatastore} (${ds_id})"
  else
    echo "  datastore override: ${CopyApplianceDatastore}"
  fi

  if [[ -z "${CopyApplianceNetwork:-}" ]]; then
    if [[ -z "$net_id" ]]; then
      echo "ERROR: source VM has no network id" >&2
      return 1
    fi
    net_name=$(curl -sk -H "Authorization: Bearer $TOKEN" \
      "https://${ForkliftInventoryHost}/providers/vsphere/${ClusterID}/networks/${net_id}" \
      2>/dev/null | jq -r '.name // empty')
    if [[ -z "$net_name" ]]; then
      echo "ERROR: could not resolve network name for ${net_id}" >&2
      return 1
    fi
    CopyApplianceNetwork="$net_name"
    echo "  network from source: ${CopyApplianceNetwork} (${net_id})"
  else
    echo "  network override: ${CopyApplianceNetwork}"
  fi
}

# Ensure a CopyApplianceTemplate exists for the vSphere provider (Toehold prerequisite).
# MTV plans stay CopyApplianceTemplateNotReady until this CR is Ready.
# Datastore/network default from the scenario source VM (FC or iSCSI); override via env if set.
EnsureCopyApplianceTemplate()
{
  : "${CopyApplianceFolder:=/Perf/vm/Perf_ToeHold}"
  : "${CopyApplianceBaseDiskImage:=registry.redhat.io/rhel9/rhel-guest-image:9.5}"
  : "${CopyApplianceBuilderImage:=}"
  # MTV looks up the template by this exact name: <provider>-copy-appliance-template
  local catpl_name="${provider_name}-copy-appliance-template"
  local builder_line=""
  : "${CopyApplianceTemplateName:=${catpl_name}}"

  ResolveCopyAppliancePlacementFromSourceVM || return 1

  if [[ -z "${CopyApplianceDatastore:-}" || -z "${CopyApplianceNetwork:-}" ]]; then
    echo "ERROR: CopyApplianceDatastore/Network unresolved" >&2
    return 1
  fi

  if [[ -z "${CopyApplianceBuilderImage}" ]]; then
    CopyApplianceBuilderImage="$(_forklift_operator_image COPY_APPLIANCE_TEMPLATE_BUILDER_IMAGE)"
  fi
  if [[ -n "${CopyApplianceBuilderImage}" ]]; then
    builder_line="  builderImage: ${CopyApplianceBuilderImage}"
  fi

  echo "------------------------------------------------------------------------------------"
  echo "Ensuring CopyApplianceTemplate for Toehold:"
  echo "  name:       ${catpl_name}  (required MTV name)"
  echo "  provider:   ${provider_name}"
  echo "  folder:     ${CopyApplianceFolder}"
  echo "  datastore:  ${CopyApplianceDatastore}"
  echo "  network:    ${CopyApplianceNetwork}"
  echo "  template:   ${CopyApplianceTemplateName}"
  echo "  baseDisk:   ${CopyApplianceBaseDiskImage}"
  echo "------------------------------------------------------------------------------------"

  # Controller also reads the base-disk image from ForkliftController when empty on the CR path.
  oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge \
    -p "{\"spec\":{\"copy_appliance_template_base_disk_container_image_fqin\":\"${CopyApplianceBaseDiskImage}\"}}" \
    2>/dev/null || true

  # Provider settings used by MTV's copyApplianceTemplateSync (keep CR in sync).
  oc patch provider "$provider_name" -n "$SourceMTVns" --type=merge \
    -p "{\"spec\":{\"settings\":{\"copyApplianceDatastore\":\"${CopyApplianceDatastore}\",\"copyApplianceFolder\":\"${CopyApplianceFolder}\",\"copyApplianceNetwork\":\"${CopyApplianceNetwork}\"}}}"

  # Drop wrongly named leftover from earlier automation (if present).
  oc delete copyappliancetemplate "copy-appliance-${provider_name}" -n "$SourceMTVns" --ignore-not-found=true 2>/dev/null || true

  cat > "$TempFolder/$YMLsFolder/CreateCopyApplianceTemplate.yaml" << __EOF__
apiVersion: forklift.konveyor.io/v1beta1
kind: CopyApplianceTemplate
metadata:
  name: ${catpl_name}
  namespace: ${SourceMTVns}
spec:
  provider:
    apiVersion: forklift.konveyor.io/v1beta1
    kind: Provider
    name: ${provider_name}
    namespace: ${SourceMTVns}
  folder: ${CopyApplianceFolder}
  datastore: ${CopyApplianceDatastore}
  network: ${CopyApplianceNetwork}
  templateName: ${CopyApplianceTemplateName}
${builder_line}
  baseDisk:
    containerImage: ${CopyApplianceBaseDiskImage}
  resources:
    cpu: 2
    memoryMiB: 4096
__EOF__

  oc apply -f "$TempFolder/$YMLsFolder/CreateCopyApplianceTemplate.yaml"

  echo "Waiting for CopyApplianceTemplate/${catpl_name} to become Ready..."
  local attempt phase ready msg
  for ((attempt=1; attempt<=60; attempt++)); do
    ready=$(oc get copyappliancetemplate "$catpl_name" -n "$SourceMTVns" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    phase=$(oc get copyappliancetemplate "$catpl_name" -n "$SourceMTVns" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)
    msg=$(oc get copyappliancetemplate "$catpl_name" -n "$SourceMTVns" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || true)
    echo "  attempt ${attempt}/60 phase=${phase:-?} Ready=${ready:-?} ${msg}"
    if [[ "$ready" == "True" ]]; then
      echo "CopyApplianceTemplate/${catpl_name} is Ready"
      return 0
    fi
    sleep 10
  done

  echo "ERROR: CopyApplianceTemplate/${catpl_name} did not become Ready" >&2
  oc get copyappliancetemplate "$catpl_name" -n "$SourceMTVns" -o yaml >&2 || true
  return 1
}

# Get Network, Datastore and ESXi Host of each VM using GOVC
# That data will enable accurate mapping of VMs to networks, datastores and ESXi hosts
CreateNetworkDatastoreHostsLists()
{
  grep -v "id:" $TempFolder/list_of_vms.txt | awk '{print $2}' > $TempFolder/vm_names_file.txt
  vSphere_url="${provider_url#*://}"
  vSphere_url="${vSphere_url%%/*}"

  ansible-playbook `pwd`/GOVC/CreateNetworkDatastoreHostsLists.yaml -e vSphere_url="$vSphere_url" -e vm_names_file="$TempFolder/vm_names_file.txt" -e outPath="$TempFolder" -v
  if [ $? -ne 0 ]; then
    echo "ERROR: CreateNetworkDatastoreHostsLists.yaml playbook failed - networklist.txt/storagelist.txt were not populated. Aborting." >&2
    exit 1
  fi
}

##################################################
#####                  MAIN                  #####
##################################################

ProviderSecretName=$(echo $provider_name"-secret")
TempFolder="/home/$USER/TempFiles"
YMLsFolder="ConfigYMLfiles"
# total_vms allows for limiting size of list_of_vms.txt to specific number of vms (var is not required - when not defined entire list is used)
#total_vms=2
TotalRetriesCycles=1
MaxRetriesCycles=60    # 10min timeout

# Check if HostNetwork is not defined from tests.yaml if not then set it to Migration
# Matches ESXi VMkernel port group "Migration" (172.15.32.x) — not vmk0/vmk1 device names
# Change due to new configuration with cloud99 LTA
: ${HostNetwork="Migration"}

# Migration method from tests.yaml:
#   vddk    → VDDKURL=${VDDK_IMAGE_8}
#   nfc     → VDDKURL=${NFC_IMAGE}
#   toehold → VDDKURL empty (no provider image; feature_copy_appliance fallback)
: ${method:=vddk}
case "$method" in
  vddk|nfc|toehold)
    ;;
  *)
    echo "ERROR: unsupported method='$method' (expected: vddk|nfc|toehold)" >&2
    exit 1
    ;;
esac

# Trim CR/LF/spaces from Bitwarden values (UI paste often adds a trailing newline)
VDDKURL="$(printf '%s' "${VDDKURL}" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

# Toehold must not carry a leftover image from a previous scenario / Bitwarden expand.
if [[ "$method" == "toehold" ]]; then
  VDDKURL=""
fi

if [[ -z "${VDDKURL}" && "$method" != "toehold" ]]; then
  echo "ERROR: VDDKURL is empty for method=$method" >&2
  if [[ "$method" == "nfc" ]]; then
    echo "  For NFC set NFC_IMAGE in Bitwarden (tests.yaml uses VDDKURL: \${NFC_IMAGE})" >&2
  else
    echo "  For VDDK set VDDK_IMAGE_8 in Bitwarden (tests.yaml uses VDDKURL: \${VDDK_IMAGE_8})" >&2
  fi
  exit 1
fi

: ${StorageOffload:=false}
echo "Migration method: ${method}"
echo "StorageOffload: ${StorageOffload}"
echo "Provider vddkInitImage: ${VDDKURL:-<empty>}"
echo "HostNetwork (ESXi VMkernel for Host CR): ${HostNetwork}"
if [[ "$method" == "vddk" && "$StorageOffload" == "true" ]]; then
  echo "Mode: VDDK + storage offload (stock MTV controller/virt-v2v images)"
elif [[ "$method" == "vddk" ]]; then
  echo "Mode: VDDK transfer (stock MTV controller/virt-v2v images)"
elif [[ "$method" == "nfc" ]]; then
  echo "Mode: NFC Belay (NFC transfer image + Belay ForkliftController images)"
elif [[ "$method" == "toehold" ]]; then
  echo "Mode: Toehold / copy-appliance (no VDDK image; feature_copy_appliance=true)"
fi

if [[ -z "${esx_os_user}" || -z "${esx_os_pw}" ]]; then
  echo "ERROR: esx_os_user / esx_os_pw must be set (Bitwarden / run-with-secrets) to create Host secrets" >&2
  exit 1
fi

ClusterLogin

# Switch ForkliftController images for method (vddk / vddk+offload / nfc) before provider work
ApplyTransferStackImages

# Create TempFolder for temporary files
mkdir -p $TempFolder
mkdir -p $TempFolder/$YMLsFolder
CreateSourceProvider
CreateProviderSecret


while [ "$(CheckProviderStatus)" != "Ready" ] && [ $TotalRetriesCycles -le $MaxRetriesCycles ]
do
  echo "Cycle #"$TotalRetriesCycles:" PROVIDER Status:" $(CheckProviderStatus) ", WAITING FOR READY STATUS"
  TotalRetriesCycles=$((TotalRetriesCycles+1))
  sleep 10  # 10Min timeout , 10 seconds
done


if [ $TotalRetriesCycles -ge $MaxRetriesCycles ]
then
  echo "PROVIDER status is not 'Ready' , abort script"
  exit 1
fi

TOKEN=$(oc whoami -t)
ForkliftInventoryHost=$(oc get routes -n$SourceMTVns | grep forklift-inventory | awk {'print $2'})
ClusterID=$(curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere -k 2>/dev/null | jq -r --arg name "$provider_name" '.[] | select(.name == $name) | .id')

# Toehold needs a Ready CopyApplianceTemplate before Plans can proceed.
# Placement (datastore/network) follows the scenario source VM so FC vs iSCSI both work.
if [[ "$method" == "toehold" ]]; then
  EnsureCopyApplianceTemplate || exit 1
fi

TotalHosts=$(curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/hosts/ -k 2>/dev/null | jq '. | length')
HostsID=$(curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/hosts/ -k 2>/dev/null | jq -r '.[].id')

for HostID in $HostsID
do
  # First matching adapter IP for HostNetwork (port group name, e.g. Migration — cloud99 LTA)
  HostIP=$(curl -H "Authorization: Bearer $TOKEN" "https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/hosts/$HostID" -k 2>/dev/null | jq -r --arg HostNetwork "$HostNetwork" '[.networkAdapters[]? | select(.name | test($HostNetwork; "i")) | .ipAddress] | first // empty')

  if [[ -z "$HostIP" || "$HostIP" == "null" ]]; then
    echo "ERROR: No IP for HostNetwork='${HostNetwork}' on ${HostID}. Check ESXi VMkernel port group name." >&2
    curl -H "Authorization: Bearer $TOKEN" "https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/hosts/$HostID" -k 2>/dev/null | jq -r '.networkAdapters[]? | "  adapter=\(.name) ip=\(.ipAddress)"' >&2
    exit 1
  fi
  echo "Host ${HostID}: ipAddress=${HostIP} (HostNetwork=${HostNetwork})"

cat > $TempFolder/$YMLsFolder/Create-$HostID-Secret.yaml << __EOF__
apiVersion: v1
kind: Secret
metadata:
  name: vsphere-${HostID}-secret
  namespace: ${SourceMTVns}
  labels:
    createdForResource: ${HostID}
    createdForResourceType: hosts
type: Opaque
data:
  insecureSkipVerify: dHJ1ZQ==
  ip: $(echo -n "$HostIP" | base64 -w0)
  password: $(echo -n "${esx_os_pw}" | base64 -w0)
  provider: $(echo -n "$provider_name" | base64 -w0)
  user: $(echo -n "${esx_os_user}" | base64 -w0)
__EOF__

cat > $TempFolder/$YMLsFolder/Create-$HostID-Config.yaml << __EOF__
apiVersion: forklift.konveyor.io/v1beta1
kind: Host
metadata:
  name: ${provider_name}-${HostID}-config
  namespace: ${SourceMTVns}
spec:
  id: ${HostID}
  ipAddress: ${HostIP}
  provider:
    name: ${provider_name}
    namespace: ${SourceMTVns}
  secret:
    name: vsphere-${HostID}-secret
    namespace: ${SourceMTVns}
__EOF__

  # Secret first so Host does not reference a missing secret (UI error: secret cannot be found)
  oc apply -f $TempFolder/$YMLsFolder/Create-$HostID-Secret.yaml
  oc apply -f $TempFolder/$YMLsFolder/Create-$HostID-Config.yaml

done

##echo "Get Networks List"
##curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/networks/ -k 2>/dev/null | jq -r '.[] | "\(.id) \(.name)"' > $TempFolder/networklist.txt

##echo "Get All Datastores List"
##curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/datastores/ -k 2>/dev/null | jq -r '.[] | "\(.id) \(.name)"' > $TempFolder/storagelist.txt

# Get only Datastores with name containing "PerfTest"
#curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/datastores/ -k 2>/dev/null | jq -r '.[] | select(.name | test("PerfTest";"i")) | "\(.id) \(.name)"' > $TempFolder/storagelist.txt


echo "Create VMs list"
if [ "$MixedVMs" == true ]; then
  echo "Creating Mixed VMs list"
  IFS='|' read -r RHEL_VMs WIN_VMs <<< "$VMsPrefix"
  VMsCount=$((total_vms/2))

  VMsTestList=$(curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/vms -k 2>/dev/null | \
  jq --arg rhelpat "^$RHEL_VMs" \
     --arg winpat "^$WIN_VMs" \
     --argjson count "$VMsCount" \
     -r '
    # 1. Select all RHEL VMs
      (
          [.[] | select(.name | test($rhelpat))] | 
          sort_by(.name | split("-") | last | tonumber? // 0) | 
          .[0:$count]
      )
    # 2. Select all WIN VMs
      ,
      (
          [.[] | select(.name | test($winpat))] | 
          sort_by(.name | split("-") | last | tonumber? // 0) |
          .[0:$count]
      )
    # 3. Combine the two lists
      | sort_by(.name | split("-") | last | tonumber? // 0)[]
      | "\(.id) \(.name)"
  ')
else
  VMsTestList=$(curl -H "Authorization: Bearer $TOKEN" https://$ForkliftInventoryHost/providers/vsphere/$ClusterID/vms -k 2>/dev/null | jq --arg pattern "^$VMsPrefix" -r '[.[] | select(.name | test($pattern))] | sort_by(.name | split("-") | last | tonumber? // 0 )[] | "\(.id) \(.name)"')
fi

echo "$VMsTestList" | awk '{print "  - id: " $1 "\n    name: " $2}' > $TempFolder/list_of_vms.txt
# Limit number of vms to desired amount
# If the variable total_vms is defined and greater than 0
if [[ -n "$total_vms" && "$total_vms" -gt 0 ]]; then
    # Calculate the number of lines to keep (total_vms * 2)
    total_vms_lines=$(( total_vms * 2 ))
    # Truncate original_file.txt to total_vms_lines
    head -n "$total_vms_lines" $TempFolder/list_of_vms.txt > $TempFolder/temp.txt && mv $TempFolder/temp.txt $TempFolder/list_of_vms.txt
fi

# Otherwise, count the number of lines in list_of_vms.txt
total_vms=$(($(wc -l < "$TempFolder/list_of_vms.txt") / 2))


# Print the total VMs used in this migration
echo "total vms used in this migration are $total_vms"

# Create Network & Datastore for mapping 
# Create Hosts Lists for Metrics collection
CreateNetworkDatastoreHostsLists
