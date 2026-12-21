# NetApp ASA Trident — install + offload (any OCP cloud)

SC for ASA offload TCs **12.x**: `netapp-asa-perf-iscsi`

Folder: `config/csi_drivers_deploy/netapp/`

---

## Which flow?

| Situation | Flow |
|-----------|------|
| **New cluster** — no Trident yet | **Full install** (A → B → C below) |
| **Trident already running** — fix ASA secrets / TBC / offload | **Short fix** (only this) |

### Short fix (Trident already installed)

```bash
cd config/csi_drivers_deploy/netapp

# Edit 05 managementLIF + svm first, then:
bws run -- ./create-asa-secrets.sh
oc apply -f 05-TridentBackendConfig_tbc-asa-perf.yaml
oc get tbc -n trident -o wide    # must be Bound / Success

# then re-run TC 12.0
```

Skip `00`–`03` and `06` if pods + SC already exist.

---

## Per-cluster values (from BWS — never commit)

| Item | Env / field |
|------|-------------|
| Trident / MTV mgmt IP | `STORAGE_NETAPP_ASA_MGMT_IP` → TBC `managementLIF` / MTV `STORAGE_HOSTNAME` |
| User / password | `STORAGE_NETAPP_ASA_USER` / `STORAGE_NETAPP_ASA_PW` |
| SVM | `ONTAP_SVM` — must match TBC `spec.svm` |
| TBC | `tbc-asa-perf` |
| SC | `netapp-asa-perf-iscsi` |

Do not leave an old AFF backend or MTV `ontap` secret pointed at a different array while the SC is ASA.

---

## Files

| # | File | Apply? |
|---|------|--------|
| 00 | `00-namespace.yaml` | yes |
| 01 | `01-operatorgroup.yaml` | yes — AllNamespaces in `trident` (**never** `openshift-operators`) |
| 02 | `02-subscription_trident-operator.yaml` | yes |
| 03 | `03-TridentOrchestrator.yaml` | yes |
| 04 | `04-netapp-backend-secret.yaml` | **NO** — placeholder only; use script |
| — | `create-asa-secrets.sh` | **yes** via `bws run` (CSI + MTV secrets) |
| 05 | `05-TridentBackendConfig_tbc-asa-perf.yaml` | yes — after secrets; edit LIF + svm |
| 06 | `06-storageclass_netapp-asa-perf-iscsi.yaml` | yes |

---

## Full install (new cluster only)

```bash
cd config/csi_drivers_deploy/netapp

# A) Operator + CSI (once per cluster)
oc apply -f 00-namespace.yaml
oc apply -f 01-operatorgroup.yaml
oc apply -f 02-subscription_trident-operator.yaml
oc get csv -n trident -w          # Succeeded; only 1 trident CSV cluster-wide
oc apply -f 03-TridentOrchestrator.yaml
oc get pods -n trident            # controller + nodes Running

# B) Secrets (ALWAYS via BWS script — never oc apply 04)
chmod +x create-asa-secrets.sh
bws run -- ./create-asa-secrets.sh

# C) Backend + SC (edit managementLIF + svm in 05 first)
oc apply -f 05-TridentBackendConfig_tbc-asa-perf.yaml
oc apply -f 06-storageclass_netapp-asa-perf-iscsi.yaml

oc get tbc -n trident -o wide     # must be Bound / Success
```

If Trident is already up, use **Short fix** at the top instead of Full install.

### Verify before offload TC 12.x

```bash
oc get tbc -n trident -o wide
# PHASE=Bound STATUS=Success

oc get secret ontap -n openshift-mtv -o go-template='{{range $k,$v := .data}}{{$k}}={{len $v}}{{"\n"}}{{end}}'
# STORAGE_HOSTNAME / USER / PASSWORD / ONTAP_SVM all non-zero
```

Then run TC `1vm-asa-1tb-offload-cold-tc12-0`.

---

## Lessons learned (why offload failed)

1. **`oc apply -f 04`** with `REPLACE_WITH_…` → TBC **401** → PVCs Pending → populate `FailedScheduling` / unbound PVC.
2. **MTV `ontap` secret** still pointed at a previous AFF array while SC is ASA → offload talks to the wrong array. Keep LIF + SVM aligned with the ASA TBC.
3. **`bws run -- oc create … --dry-run -o json | oc apply`** breaks when password has special chars (`yaml: mapping values…`). Use **`create-asa-secrets.sh`** (direct `oc create`, no JSON pipe).
4. Trident Subscription must stay in ns **`trident`**, not `openshift-operators` (CSV flood).

---

## Other labs

Edit before apply:
- `05`: `managementLIF` + `svm`
- `create-asa-secrets.sh`: require `ONTAP_SVM` (or `export ONTAP_SVM=…` before `bws run`)

```bash
ONTAP_SVM=svm_<lab> bws run -- ./create-asa-secrets.sh
```
