# CSI drivers deploy (OCP lab)

| Dir | What |
|-----|------|
| [`netapp/`](netapp/README.md) | NetApp ASA Trident + offload (TC 12.x) |
| [`ibm/`](ibm/README.md) | IBM Block CSI manual GitHub install (TC 9.x) |
| [`pure/`](pure/README.md) | Pure FlashArray via Portworx PX-CSI + offload (TC 13.x) |
| [`mtv-offload-secrets_by_automation/`](mtv-offload-secrets_by_automation/) | MTV secret templates only (placeholders — use vendor scripts) |

NetApp offload SC: `netapp-asa-perf-iscsi`  
IBM offload SC: `ibm-perf-iscsi`  
Pure offload SC: `pure-perf-iscsi`

## Same flow, different CSI product

| Step | IBM | NetApp | Pure |
|------|-----|--------|------|
| 00 ns | `ibm-block-csi` | `trident` | `portworx` |
| Operator | GitHub YAML | Trident Subscription | Portworx Subscription |
| Backend | secret + IBMBlockCSI CR | secret + TBC | `px-pure-secret` + StorageCluster |
| SC | `ibm-perf-iscsi` | `netapp-asa-perf-iscsi` | `pure-perf-iscsi` |
| Extra edit | pool name | SVM / mgmt LIF | API token (`STORAGE_PURE_API_TOKEN`); optional `dataInterface` — **omit** `PURE_ISCSI_ALLOWED_IFACES` unless `iscsiadm` ifaces exist |
