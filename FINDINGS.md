# Engineering Log, Troubleshooting & Kubernetes Findings (Besu 26.11.3 + Web3Signer 26.12.0)

Complete technical record of building, hardening, debugging, and verifying the **Hyperledger Besu (`26.11.3`) + Consensys Web3Signer (`26.12.0`)** Helm chart on Kubernetes (`kind`) with **HashiCorp Vault**, **External Secrets Operator (ESO)**, a **zero-downtime `key-reloader` sidecar**, and **zero-trust `NetworkPolicy`** rules.

---

## 1. What We Built

| Component | Kubernetes Kind | Hardening & Key Details |
|---|---|---|
| **Besu (`26.11.3`)** | `StatefulSet` + `Service` + `PVC` (`1Gi`) + `ConfigMap` (QBFT genesis) + `ExternalSecret` (nodekey) | `runAsNonRoot: true`, `runAsUser: 1000`, `fsGroup: 1000`, `readOnlyRootFilesystem: true`, `capabilities.drop: ["ALL"]`, `emptyDir` at `/tmp` (`BESU_PID_PATH=/tmp/pid`), `-XX:MaxRAMPercentage=70.0` (0.68 GB heap in 1Gi limit), `/liveness` probes, Prometheus `:9545` |
| **Web3Signer (`26.12.0`)** | `Deployment` + `Service` + `SecretStore` + `ExternalSecret` | `eth1` mode proxying to Besu `:8545`, zero hardcoded keys in Git, `runAsNonRoot: true`, `runAsUser: 1000`, `fsGroup: 1000`, `readOnlyRootFilesystem: true`, `/keys` mounted read-only (`defaultMode: 0440`), `/upcheck` & `/healthcheck` probes (`:9000`), Prometheus `:9001` |
| **`key-reloader` sidecar** | Sidecar container (`curlimages/curl:8.12.1`) | Watches Kubernetes's atomic `/keys/..data` symlink every 30s and calls `POST http://127.0.0.1:9000/reload` over pod loopback for zero-downtime key updates |
| **Zero-Trust Networking** | `NetworkPolicy` (2 policies: Besu & Web3Signer) | Default-deny `Ingress` + `Egress`; Besu `:8545` accepts traffic **only** from Web3Signer; Web3Signer egress restricted **only** to DNS `:53` + Besu `:8545` |
| **Secrets Platform** | HashiCorp Vault (`dev` mode) + ESO (`v1`) | Declarative configs in `examples/vault-values.yaml` & `examples/eso-values.yaml`, cleanly separated from the application chart |

---

## 2. Bugs & Errors Encountered (and How We Fixed Each)

### Error 1: Web3Signer `ErrImagePull` on Tag `26.12.1`
- **Symptom:**
  ```text
  pod/demo-besu-web3signer-web3signer-76fb658d77-w2hnm   1/2   ErrImagePull
  ```
- **Root Cause:** The cloned `web3signer/CHANGELOG.md` on `main` referenced `26.12.1`, which was not yet published on Docker Hub.
- **Fix:** Updated `web3signer.image.tag` in `values.yaml` to the published release tag `"26.12.0"`. Both `web3signer` and `key-reloader` immediately reached `2/2 Running`.

### Error 2: Besu `Unknown options: '--miner-enabled', '--miner-coinbase'`
- **Symptom:**
  ```text
  Unknown options: '--miner-enabled', '--miner-coinbase=0xfe3b557e8fb62b89f4916b721be55ceb828dbd73'
  Possible solutions: --miner-extra-data, --min-gas-price, --min-priority-fee
  ```
- **Root Cause:** Besu 26.x removed legacy PoW mining flags.
- **Fix:** Removed `--miner-enabled` and `--miner-coinbase` from `templates/besu-statefulset.yaml`.

### Error 3: Besu `--network=dev is no longer supported`
- **Symptom:**
  ```text
  --network=dev is no longer supported and Besu will not start.
  PoW mining has been removed; this network cannot produce blocks.
  ```
- **Root Cause:** Even though `besu/config/src/main/resources/dev.json` still exists in the repo, Besu 26.x rejects `--network=dev` at startup.
- **Fix:** Replaced `--network=dev` with a custom `--genesis-file=/etc/besu/genesis/genesis.json` (`ConfigMap`) and `--node-private-key-file=/etc/besu/nodekey/key` (synced from Vault via ESO so zero keys are committed to Git).

### Error 4: Besu `Clique Block Production (mining) is no longer supported`
- **Symptom:**
  ```text
  Failed to start Besu: Clique Block Production (mining) is no longer supported.
  It is still possible to sync existing Clique networks if they are migrated to PoS.
  ```
- **Root Cause:** Besu 26.11.3 also removed Clique block production; **QBFT** is the active standalone consensus engine.
- **Fix:** Switched `templates/besu-genesis-configmap.yaml` to **QBFT** (`blockperiodseconds: 2`, `epochlength: 30000`, `requesttimeoutseconds: 5`, QBFT `mixHash`, and exact RLP-encoded `extraData` verified against `QbftExtraDataCodec.java`: `0xf83aa0<32-byte-zeros>d594<20-byte-validator-addr>c080c0`).

### Error 5: Besu Rejected `gasPrice: "0x0"` (`code: -32009`)
- **Symptom:**
  ```json
  {"jsonrpc":"2.0","id":3,"error":{"code":-32009,"message":"Gas price below configured minimum gas price"}}
  ```
- **Root Cause:** Our London (EIP-1559) genesis had a default base fee of 1 gwei (`0x3b9aca00`). Notably, this error proved Web3Signer had already loaded the Vault key, signed the transaction, and forwarded `eth_sendRawTransaction` to Besu.
- **Fix:** Sent the test transaction with `"gasPrice":"0x3b9aca00"` (1 gwei); Besu accepted it and returned the tx hash.

### Error 6: QBFT Chain Stuck at `eth_blockNumber: "0x0"`
- **Symptom:** `eth_sendTransaction` returned a valid tx hash, but `eth_blockNumber` remained `"0x0"` and `eth_getTransactionReceipt` had no mined block.
- **Root Cause:** Setting `--p2p-enabled=false` prevented Besu's QBFT consensus loop from starting block production.
- **Fix:** Enabled `besu.p2p.enabled: true` with `--discovery-enabled=false` (`besu.p2p.discoveryEnabled: false`) so QBFT seals blocks locally every 2s without discovering external peers. Block height immediately advanced (`0x15` → `0x25`) and mined our transaction!

### Error 7: `NetworkPolicy` Server-Side Apply Schema Failure
- **Symptom:**
  ```text
  Error: UPGRADE FAILED: failed to create resource: server-side apply failed for object
  consensys-lab/demo-besu-web3signer-besu networking.k8s.io/v1, Kind=NetworkPolicy:
  .spec.egress[1].to[0].podSelector.app.kubernetes.io/component: field not declared in schema
  ```
- **Root Cause:** `helm lint .` passed, but two `nindent 12` directives under `egress[].to[].podSelector.matchLabels` in `templates/networkpolicy.yaml` placed the labels at the same indentation level as `matchLabels` instead of nested beneath it.
- **Fix:** Changed both to `nindent 14`; `helm upgrade --install` succeeded cleanly with both NetworkPolicies created.

---

## 3. Upstream Kubernetes & Container Findings (For Consensys)

1. **Web3Signer standard `docker/Dockerfile` uses non-numeric `USER web3signer`:**
   - `useradd --system ... web3signer` + `USER web3signer` fails Kubernetes `runAsNonRoot: true` unless an explicit numeric `runAsUser` is set (`CreateContainerConfigError: image has non-numeric user (web3signer)`).
   - `docker/Dockerfile.distroless` already uses numeric UID `65532` (`gcr.io/distroless/java25-debian13:nonroot`) and pre-extracts `libblst.so` so `/tmp` isn't even needed under `readOnlyRootFilesystem: true`.
   - **Suggested upstream PR:** Pin a numeric UID/GID (e.g., `USER 1000:1000`) in `web3signer/docker/Dockerfile`.
2. **Besu `docker/Dockerfile` ends in `USER root`:**
   - Required by `besu-entry.sh` to `chown` volumes when running as root, which triggers kubelet rejection under `runAsNonRoot: true` if `runAsUser` is omitted.
   - Setting `runAsUser: 1000` + `fsGroup: 1000` makes `besu-entry.sh` skip `chown` cleanly, and mounting `/tmp` (`BESU_PID_PATH=/tmp/pid`) enables full `readOnlyRootFilesystem: true`.
3. **Secret volume permissions (`defaultMode: 0440`):**
   - `defaultMode: 0400` fails for non-root containers because kubelet sets projected Secret file ownership to `root:<fsGroup>`. Using `defaultMode: 0440` with matching `fsGroup` lets both Web3Signer and `key-reloader` read `/keys/key.yaml`.
4. **Etcd secret security trade-off:**
   - ESO + `file-raw` stores base64-encoded keys in K8s Secrets (etcd). For production, Web3Signer's native HashiCorp Vault (`type: hashicorp`), cloud KMS, or AWS Nitro Enclaves keep raw private keys out of etcd entirely.

---

## 4. Exact Test Commands & Verified Outputs

> **Note on Test Keys:** The private keys used in the `vault kv put` commands below are Hyperledger Besu's well-known, publicly published test keys from [`besu/config/src/main/resources/dev.json`](https://github.com/besu-eth/besu/blob/main/config/src/main/resources/dev.json). They are for local `kind` testing only, **never** use them on mainnet or with real funds.

### A. Cluster, Vault, ESO & Chart Deployment
```bash
kind create cluster --name consensys-lab

helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo add external-secrets https://charts.external-secrets.io
helm repo update

helm upgrade --install vault hashicorp/vault \
  -n vault --create-namespace \
  -f examples/vault-values.yaml
kubectl wait -n vault --for=condition=Ready pod/vault-0 --timeout=120s

kubectl exec -n vault vault-0 -- env VAULT_TOKEN=root \
  vault kv put secret/web3signer/eth1 \
  privateKey="0x8f2a55949038a9610f50fb23b5883af3b4ecb3c3bb792cbcefbd1542c692be63"

helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace \
  -f examples/eso-values.yaml
kubectl wait -n external-secrets --for=condition=Available deploy/external-secrets --timeout=120s

kubectl create namespace consensys-lab
kubectl create secret generic vault-token -n consensys-lab --from-literal=token=root

helm lint .
helm upgrade --install demo . -n consensys-lab
kubectl get secretstore,externalsecret,netpol,pods,pvc -n consensys-lab
```

**Observed output:**
```text
secretstore.external-secrets.io/vault-backend                          Valid          True
externalsecret.external-secrets.io/demo-besu-web3signer-web3signer-keys SecretSynced  True
networkpolicy.networking.k8s.io/demo-besu-web3signer-besu              (applied)
networkpolicy.networking.k8s.io/demo-besu-web3signer-web3signer        (applied)
pod/demo-besu-web3signer-besu-0                                        1/1  Running  0 restarts
pod/demo-besu-web3signer-web3signer-696df88b5d-q2wph                   2/2  Running  0 restarts
persistentvolumeclaim/data-demo-besu-web3signer-besu-0                 Bound  1Gi
```

### B. Health, Account Loading & Block Production (`curl`)
```bash
# Port-forward Web3Signer in a separate terminal:
kubectl port-forward -n consensys-lab svc/demo-besu-web3signer-web3signer 9000:9000

# 1. Web3Signer healthcheck
curl -s http://localhost:9000/healthcheck && echo ""
# Output: {"status":"UP","checks":[{"id":"default-check","status":"UP"}],"outcome":"UP"}

# 2. Verify Vault -> ESO -> Web3Signer loaded the signing account
curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_accounts","params":[],"id":1}' && echo ""
# Output: {"jsonrpc":"2.0","id":1,"result":["0xfe3b557e8fb62b89f4916b721be55ceb828dbd73"]}

# 3. Verify Web3Signer proxies to Besu and QBFT is producing blocks
curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' && echo ""
# Output: {"jsonrpc":"2.0","id":1,"result":"0x15"}
```

### C. End-to-End Signed ETH Transaction (Web3Signer → Besu)
```bash
TX_HASH=$(curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_sendTransaction","params":[{"from":"0xfe3b557e8fb62b89f4916b721be55ceb828dbd73","to":"0x627306090abaB3A6e1400e9345bC60c78a8BEf57","value":"0xde0b6b3a7640000","gas":"0x5208","gasPrice":"0x3b9aca00"}],"id":2}' \
  | sed -n 's/.*"result":"\([^"]*\)".*/\1/p')
echo "TX_HASH=$TX_HASH"
sleep 3
curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getTransactionReceipt\",\"params\":[\"$TX_HASH\"],\"id\":3}" && echo ""
```

**Observed output:**
```text
TX_HASH=0x5fa93e542a8819c4476c4f033d3c056101ea6fed83355a6982df979009023f8d
{"jsonrpc":"2.0","id":3,"result":{"blockHash":"0xb0ca5a7fa3d12a1aa91d39cd82bd45355a730c1f0eb0ef920f6fa4b44cb959d8","blockNumber":"0x25","cumulativeGasUsed":"0x5208","from":"0xfe3b557e8fb62b89f4916b721be55ceb828dbd73","gasUsed":"0x5208","effectiveGasPrice":"0x3b9aca00","status":"0x1","to":"0x627306090abab3a6e1400e9345bc60c78a8bef57","transactionHash":"0x5fa93e542a8819c4476c4f033d3c056101ea6fed83355a6982df979009023f8d","transactionIndex":"0x0","type":"0x0"}}
```

### D. Zero-Downtime Key Hot-Reload Test (Vault → ESO → `key-reloader` → `/reload`)
```bash
# Update Vault secret to Account 2's dev key (version 2)
kubectl exec -n vault vault-0 -- env VAULT_TOKEN=root \
  vault kv put secret/web3signer/eth1 \
  privateKey="0xc87509a1c067bbde78beb793e6fa76530b6382a4c0241e5e4a9ec0a0f44dc0d3"

# Watch key-reloader sidecar detect the update and trigger POST /reload
kubectl logs -n consensys-lab -l app.kubernetes.io/component=web3signer -c key-reloader -f
```

**Observed output:**
```text
2026-12-06T19:13:53Z Detected /keys update, triggering Web3Signer /reload
{"code":202,"message":"Reload operation accepted and is running in the background. Use GET /reload to check status."}
2026-12-06T19:13:54Z Web3Signer /reload succeeded
```
*(Zero pod restarts; Web3Signer immediately loaded the new signing key in the background.)*
