# Besu + Web3Signer Kubernetes Helm Chart

A security-hardened Helm chart for running **Hyperledger Besu** (`26.11.3`, Ethereum execution client) alongside **Consensys Web3Signer** (`26.12.0`, remote signing service) on Kubernetes—complete with **HashiCorp Vault + External Secrets Operator (ESO)**, **zero-downtime key reloading**, and **zero-trust `NetworkPolicy`** isolation.

## Architecture

```text
  [ HashiCorp Vault ] (namespace: vault)
         ▲
         │  SecretStore + ExternalSecret (ESO)
         ▼
  [ K8s Secrets ] ──(read-only /keys, mode 0440)──► [ Web3Signer Pod (Deployment) ]
                                                      ├── web3signer (:9000 API, :9001 metrics)
                                                      └── key-reloader sidecar (watches /keys -> POST 127.0.0.1:9000/reload)
                                                               │
                                                               │  signed eth_sendRawTransaction (:8545)
                                                               ▼
                                                    [ Besu Pod (StatefulSet + PVC) ]
                                                      └── besu (QBFT, :8545 RPC, :9545 metrics, :30303 P2P)
```

### Key Hardening & Platform Features
- **Zero hardcoded private keys:** Signing keys live in HashiCorp Vault and are synced via ESO (`SecretStore` + `ExternalSecret`) into `file-raw` (`SECP256K1`) format.
- **Zero-downtime key reload:** A lightweight `key-reloader` sidecar watches Kubernetes's atomic `/keys/..data` symlink and triggers Web3Signer's `POST /reload` endpoint over loopback—no pod restarts required.
- **Restricted Pod Security:** `runAsNonRoot: true`, explicit numeric `runAsUser` / `runAsGroup` / `fsGroup`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, and `automountServiceAccountToken: false`.
- **Container-aware JVM tuning:** `-XX:MaxRAMPercentage=70.0` paired with explicit CPU/memory requests and limits.
- **Zero-trust networking:** Default-deny `Ingress` and `Egress` `NetworkPolicy` resources restrict Besu `:8545` exclusively to Web3Signer and lock down Web3Signer egress to DNS + Besu `:8545`.
- **Besu 26.x standalone dev support:** Uses a single-node **QBFT** genesis (`ConfigMap`) because Besu 26.x removed both `--network=dev` (PoW) and Clique block production.

---

## Quickstart on `kind`

### Prerequisites
- `docker`, `kind`, `kubectl`, `helm`

### 1. Create a Local `kind` Cluster & Install Vault + ESO

> **Note:** The private keys in the local `kind` commands below are Hyperledger Besu's well-known public test keys from [`dev.json`](https://github.com/besu-eth/besu/blob/main/config/src/main/resources/dev.json)—for local testing only, **never** use on mainnet or with real funds.

```bash
kind create cluster --name consensys-lab

helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo add external-secrets https://charts.external-secrets.io
helm repo update

# Install Vault (dev mode, local in-memory)
helm upgrade --install vault hashicorp/vault \
  -n vault --create-namespace \
  -f examples/vault-values.yaml
kubectl wait -n vault --for=condition=Ready pod/vault-0 --timeout=120s

# Store a pre-funded local test key in Vault (never committed to Git)
kubectl exec -n vault vault-0 -- env VAULT_TOKEN=root \
  vault kv put secret/web3signer/eth1 \
  privateKey="0x8f2a55949038a9610f50fb23b5883af3b4ecb3c3bb792cbcefbd1542c692be63"

# Install External Secrets Operator
helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace \
  -f examples/eso-values.yaml
kubectl wait -n external-secrets --for=condition=Available deploy/external-secrets --timeout=120s
```

### 2. Deploy Besu + Web3Signer
```bash
kubectl create namespace consensys-lab
kubectl create secret generic vault-token -n consensys-lab --from-literal=token=root

helm lint .
helm upgrade --install demo . -n consensys-lab
kubectl get secretstore,externalsecret,netpol,pods,pvc -n consensys-lab
```

---

## End-to-End Verification

### 1. Port-Forward Web3Signer
```bash
kubectl port-forward -n consensys-lab svc/demo-besu-web3signer-web3signer 9000:9000
```

### 2. Verify Health, Loaded Account, and Block Production
```bash
curl -s http://localhost:9000/healthcheck && echo ""

curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_accounts","params":[],"id":1}' && echo ""

curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":2}' && echo ""
```

### 3. Send a Signed 1 ETH Transaction (Web3Signer → Besu)
```bash
TX_HASH=$(curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"eth_sendTransaction","params":[{"from":"0xfe3b557e8fb62b89f4916b721be55ceb828dbd73","to":"0x627306090abaB3A6e1400e9345bC60c78a8BEf57","value":"0xde0b6b3a7640000","gas":"0x5208","gasPrice":"0x3b9aca00"}],"id":3}' \
  | sed -n 's/.*"result":"\([^"]*\)".*/\1/p')
echo "TX_HASH=$TX_HASH"
sleep 3
curl -s -X POST http://localhost:9000 -H "Content-Type: application/json" \
  -d "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getTransactionReceipt\",\"params\":[\"$TX_HASH\"],\"id\":4}" && echo ""
```
Confirm `"status": "0x1"` and a mined `blockNumber`.

### 4. Test Zero-Downtime Key Hot-Reload
```bash
# Update the key in Vault to a second dev account
kubectl exec -n vault vault-0 -- env VAULT_TOKEN=root \
  vault kv put secret/web3signer/eth1 \
  privateKey="0xc87509a1c067bbde78beb793e6fa76530b6382a4c0241e5e4a9ec0a0f44dc0d3"

# Watch key-reloader detect the synced Secret and trigger POST /reload (0 pod restarts)
kubectl logs -n consensys-lab -l app.kubernetes.io/component=web3signer -c key-reloader -f
```
Re-running `eth_accounts` will return `0x627306090abab3a6e1400e9345bc60c78a8bef57` with zero restarts.

---

## Production Notes
- **Native Vault / KMS:** For production, consider switching from `file-raw` K8s Secrets (base64-encoded in etcd unless KMS encryption is enabled) to Web3Signer's native `hashicorp` Vault backend, AWS KMS, Azure Key Vault, or AWS Nitro Enclaves so raw private keys never touch etcd.
- **NetworkPolicy enforcement:** `kind`'s default `kindnet` CNI does not enforce `NetworkPolicy`; use Cilium, Calico, or a managed CNI (EKS/GKE/AKS) for runtime enforcement.
- **See [`FINDINGS.md`](./FINDINGS.md)** for real-world Kubernetes & container findings discovered while testing Besu 26.11.3 and Web3Signer 26.12.0.
