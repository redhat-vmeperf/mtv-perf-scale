# IBM Block CSI — reusable install (any OCP cloud)

Manual **GitHub YAML** install (not OperatorHub). On several OCP EC builds the community package `ibm-block-csi-operator-community` is missing / wrong for storage-offload, so we install + bump the operator from IBM GitHub and pin the driver CR.

Pinned kit version: operator + driver **`1.14.0`** (bump `02` + `04` together when upgrading).

Automation SC for IBM offload TCs (9.x): **`ibm-perf-iscsi`**.

---

## Why manual (not OperatorHub)

| Issue | What we do |
|-------|------------|
| OperatorHub package often missing on OCP 5.x EC | Apply generated operator YAML from GitHub (`02`) |
| Offload needed a newer driver than catalog | Bump operator + `IBMBlockCSI` image tags together (now **1.14.0**) |
| Keep install scoped | Everything in ns **`ibm-block-csi`** (OwnNamespace OG) — no CSV flood |

Refresh `02` from upstream when bumping:
```bash
VER=v1.14.0   # or newer
curl -fsSL -o 02-ibm-block-csi-operator.yaml \
  "https://raw.githubusercontent.com/IBM/ibm-block-csi-operator/${VER}/deploy/installer/generated/ibm-block-csi-operator.yaml"
sed -i 's/namespace: default$/namespace: ibm-block-csi/' 02-ibm-block-csi-operator.yaml
# then set matching tags in 04-IBMBlockCSI.yaml
```

---

## Per-cluster values (edit before apply — never commit real endpoints)

| Variable | Where | Source |
|----------|--------|--------|
| IBM mgmt IP | CSI secret `management_address` | BWS `STORAGE_IBM_MGMT_IP` |
| user / password | CSI secret | BWS `STORAGE_IBM_USER` / `STORAGE_IBM_PW` |
| `pool` | SC params | FlashSystem pool name (change if different) |
| Driver/operator version | `02` + `04` | Keep in sync (`1.14.0` in this kit) |

SC name stay **`ibm-perf-iscsi`** for mtv-perf-scale.

---

## Files

| # | File | What |
|---|------|------|
| 00 | `00-namespace.yaml` | ns `ibm-block-csi` |
| 01 | `01-operatorgroup.yaml` | OwnNamespace OG `ibm-block-csi-vs4tq` |
| 02 | `02-ibm-block-csi-operator.yaml` | **Manual** operator + CRDs from GitHub (**1.14.0**, ns rewritten) |
| 03 | `03-ibm-backend-secret.yaml` | CSI secret **template** — use BWS for real values |
| 04 | `04-IBMBlockCSI.yaml` | Driver CR — controller/node tags **1.14.0** |
| 05 | `05-storageclass_ibm-perf-iscsi.yaml` | SC + `copy-offload: "true"` |

---

## Steps (copy/paste on any cluster)

```bash
cd config/csi_drivers_deploy/ibm

# 1) Namespace + OG + operator (manual)
oc apply -f 00-namespace.yaml
oc apply -f 01-operatorgroup.yaml
oc apply -f 02-ibm-block-csi-operator.yaml

oc get pods -n ibm-block-csi -w
# wait: ibm-block-csi-operator-* Running

# 2) CSI secret (prefer BWS — never leave REPLACE_WITH_…)
bws run -- oc create secret generic ibm-backend-secret -n ibm-block-csi \
  --from-literal=management_address="$STORAGE_IBM_MGMT_IP" \
  --from-literal=username="$STORAGE_IBM_USER" \
  --from-literal=password="$STORAGE_IBM_PW" \
  --dry-run=client -o json | oc apply -f -

# 3) Driver CR + SC
oc apply -f 04-IBMBlockCSI.yaml
oc apply -f 05-storageclass_ibm-perf-iscsi.yaml

oc get ibmblockcsi -n ibm-block-csi
oc get pods -n ibm-block-csi   # controller-0 + node-* Running
oc get sc ibm-perf-iscsi
```

### Upgrade operator/driver for offload (same cluster)

```bash
# refresh 02 from GitHub tag, sed namespace, bump 04 tags to match, then:
oc apply -f 02-ibm-block-csi-operator.yaml
oc apply -f 04-IBMBlockCSI.yaml
oc rollout status deploy/ibm-block-csi-operator -n ibm-block-csi
oc get pods -n ibm-block-csi
```

### MTV offload secret (separate from CSI)

Created by `RunMigration.sh` when `TargetStorageClass: ibm-perf-iscsi` — uses `STORAGE_IBM_*` into ns `openshift-mtv`.  
CSI secret stays in `ibm-block-csi`; MTV secret is different.

---

## Reference (kit defaults — no lab endpoints)

| Item | Value |
|------|--------|
| Namespace | `ibm-block-csi` |
| Operator image | `quay.io/ibmcsiblock/ibm-block-csi-operator:1.14.0` |
| Driver tags | controller/node `1.14.0` |
| SC | `ibm-perf-iscsi` |
