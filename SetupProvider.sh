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
    sdkEndpoint: vcenter
    # VDDKURL from tests.yaml: VDDK_IMAGE_8 (method=vddk) or NFC_IMAGE (method=nfc)
    # (do not expand image env vars in this comment — trailing newlines break YAML)
    vddkInitImage: ${VDDKURL}
  secret:
    name: ${ProviderSecretName}
    namespace: ${SourceMTVns}
__EOF__

oc apply -f $TempFolder/$YMLsFolder/CreateSourceProvider.yaml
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

# Align ForkliftController images with transfer method.
#   method=vddk (+ optional StorageOffload) → stock MTV images from operator
#   method=nfc                              → Belay NFC controller/virt-v2v/deep-inspection images
# Provider vddkInitImage is set separately from VDDKURL (VDDK_IMAGE_8 or NFC_IMAGE).
ApplyTransferStackImages()
{
  local offload="${StorageOffload:-false}"
  local mode="$method"
  if [[ "$offload" == "true" ]]; then
    mode="${method}+offload"
  fi

  echo "------------------------------------------------------------------------------------"
  echo "Transfer stack: mode=${mode}"
  echo "  provider vddkInitImage (transfer): ${VDDKURL}"
  echo "  StorageOffload: ${offload}"
  echo "------------------------------------------------------------------------------------"

  if [[ "$offload" == "true" && "$method" == "nfc" ]]; then
    echo "ERROR: StorageOffload=true is not supported with method=nfc (use method=vddk for offload)" >&2
    exit 1
  fi

  local controller_img virt_v2v_img virt_v2v_xfs_img deep_img deep_xfs_img vddk_img
  local patch_json

  case "$method" in
    vddk)
      # Stock MTV images — used for plain VDDK and for VDDK+offload
      controller_img="$(_forklift_operator_image CONTROLLER_IMAGE)"
      virt_v2v_img="$(_forklift_operator_image VIRT_V2V_IMAGE)"
      virt_v2v_xfs_img="$(_forklift_operator_image VIRT_V2V_IMAGE_XFS)"
      deep_img="$(_forklift_operator_image DEEP_INSPECTION_IMAGE)"
      deep_xfs_img="$(_forklift_operator_image DEEP_INSPECTION_IMAGE_XFS)"

      if [[ -z "$controller_img" || -z "$virt_v2v_img" || -z "$virt_v2v_xfs_img" || -z "$deep_img" || -z "$deep_xfs_img" ]]; then
        echo "ERROR: could not read stock MTV images from forklift-operator env (CONTROLLER_IMAGE/VIRT_V2V_*/DEEP_INSPECTION_*)" >&2
        exit 1
      fi

      echo "Applying stock MTV ForkliftController images (clearing any NFC Belay leftovers)..."
      echo "  controller:     $controller_img"
      echo "  virt_v2v:       $virt_v2v_img"
      echo "  virt_v2v_xfs:   $virt_v2v_xfs_img"
      echo "  deep_inspection:$deep_img"
      echo "  deep_xfs:       $deep_xfs_img"

      patch_json=$(CONTROLLER_IMG="$controller_img" VIRT_V2V_IMG="$virt_v2v_img" VIRT_V2V_XFS_IMG="$virt_v2v_xfs_img" \
        DEEP_IMG="$deep_img" DEEP_XFS_IMG="$deep_xfs_img" python3 - <<'PY'
import json, os
print(json.dumps({"spec": {
  "controller_image_fqin": os.environ["CONTROLLER_IMG"],
  "virt_v2v_image_fqin": os.environ["VIRT_V2V_IMG"],
  "virt_v2v_image_xfs_fqin": os.environ["VIRT_V2V_XFS_IMG"],
  "deep_inspection_image_fqin": os.environ["DEEP_IMG"],
  "deep_inspection_image_xfs_fqin": os.environ["DEEP_XFS_IMG"],
}}))
PY
)
      oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=merge -p "$patch_json"
      # Belay NFC left vddk_image=go-nfc; remove so provider vddkInitImage is the source of truth
      oc patch forkliftcontroller forklift-controller -n "$SourceMTVns" --type=json \
        -p='[{"op":"remove","path":"/spec/vddk_image"}]' 2>/dev/null \
        || echo "vddk_image not set on ForkliftController (ok)"
      # Controller pods read VDDK_IMAGE from this ConfigMap (envFrom) — must clear NFC leftover
      echo "Setting forklift-controller-config VDDK_IMAGE -> ${VDDKURL}"
      oc patch configmap forklift-controller-config -n "$SourceMTVns" --type=merge \
        -p "{\"data\":{\"VDDK_IMAGE\":\"${VDDKURL}\"}}"
      ;;
    nfc)
      # Belay NFC Forklift builds (override via NFC_* env if needed)
      : "${NFC_FORKLIFT_TAG:=nfc-0.1.1-1}"
      : "${NFC_CONTROLLER_IMAGE:=quay.io/openshift-cnv/forklift-controller:${NFC_FORKLIFT_TAG}}"
      : "${NFC_VIRT_V2V_IMAGE:=quay.io/openshift-cnv/forklift-virt-v2:${NFC_FORKLIFT_TAG}}"
      : "${NFC_VIRT_V2V_IMAGE_XFS:=quay.io/openshift-cnv/forklift-virt-v2:${NFC_FORKLIFT_TAG}}"
      : "${NFC_DEEP_INSPECTION_IMAGE:=quay.io/openshift-cnv/forklift-deep-inspection:${NFC_FORKLIFT_TAG}}"
      : "${NFC_DEEP_INSPECTION_IMAGE_XFS:=quay.io/openshift-cnv/forklift-deep-inspection:${NFC_FORKLIFT_TAG}}"
      # Controller-side default transfer image for Belay; provider still uses VDDKURL=${NFC_IMAGE}
      : "${NFC_CONTROLLER_VDDK_IMAGE:=${VDDKURL}}"

      echo "Applying Belay NFC ForkliftController images..."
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
  local cm_vddk="${VDDKURL}"
  [[ "$method" == "nfc" ]] && cm_vddk="${NFC_CONTROLLER_VDDK_IMAGE:-$VDDKURL}"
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

# Migration method from tests.yaml (vddk default; nfc uses VDDKURL=${NFC_IMAGE})
: ${method:=vddk}
case "$method" in
  vddk|nfc)
    ;;
  toehold)
    echo "ERROR: method=toehold is not supported yet" >&2
    exit 1
    ;;
  *)
    echo "ERROR: unsupported method='$method' (expected: vddk|nfc)" >&2
    exit 1
    ;;
esac

# Trim CR/LF/spaces from Bitwarden values (UI paste often adds a trailing newline)
VDDKURL="$(printf '%s' "${VDDKURL}" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

if [[ -z "${VDDKURL}" ]]; then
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
echo "Provider vddkInitImage: ${VDDKURL}"
echo "HostNetwork (ESXi VMkernel for Host CR): ${HostNetwork}"
if [[ "$method" == "vddk" && "$StorageOffload" == "true" ]]; then
  echo "Mode: VDDK + storage offload (stock MTV controller/virt-v2v images)"
elif [[ "$method" == "vddk" ]]; then
  echo "Mode: VDDK transfer (stock MTV controller/virt-v2v images)"
elif [[ "$method" == "nfc" ]]; then
  echo "Mode: NFC Belay (NFC transfer image + Belay ForkliftController images)"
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
