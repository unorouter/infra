#!/usr/bin/env bash
# One script, all DR/ops. The cert kubeconfig (kubeconfig.breakglass) is NOT kept on disk:
# run `dr.sh kubeconfig` first to ask a node for it over the Talos API, shred it when done;
# every request with it pages (system:admin), day-to-day kubectl goes through Teleport.
# Usage: ./scripts/dr.sh <ips|apply|destroy|bootstrap|restore|unseal|talosconfig|kubeconfig|root>
# Full runbook context: docs/dr.md
set -euo pipefail
cd "$(dirname "$0")/.."

# Node IPs are deliberately NOT in git (public repo). Source of truth is the Hetzner API,
# which needs only the token -- no tofu init, no S3 state, no working cluster. That matters:
# every consumer of this is a break-glass path where those may all be unavailable.
ips() {
  set -a && . ./tofu/.env && set +a
  curl -sf -H "Authorization: Bearer $TF_VAR_hcloud_token" 'https://api.hetzner.cloud/v1/servers' \
    | python3 -c "
import sys,json
for s in json.load(sys.stdin).get('servers',[]):
    dc=(s.get('datacenter') or {}).get('name') or (s.get('location') or {}).get('name') or '?'
    print('%-22s %-16s %-10s %s' % (s['name'], s['public_net']['ipv4']['ip'], dc, s['status']))
"
}

# single node's IP by name, for scripting: NODE_IP unorouter-node11
NODE_IP() {
  local want="${1:-unorouter-node11}"
  set -a && . ./tofu/.env && set +a
  curl -sf -H "Authorization: Bearer $TF_VAR_hcloud_token" "https://api.hetzner.cloud/v1/servers?name=$want" \
    | python3 -c "
import sys,json
s=json.load(sys.stdin).get('servers') or sys.exit('no server named $want')
print(s[0]['public_net']['ipv4']['ip'])
"
}
# awk scopes the match to the unseal_keys block; a bare list-grep would swallow any other
# YAML list ever added to the file and feed garbage into `bao operator unseal`.
SOPS_KEYS() { sops -d secrets/break-glass.sops.yaml | awk '/^unseal_keys:/{f=1;next} /^[^ ]/{f=0} f' | grep -oP '^\s*-\s*\K\S+'; }
# No standing root token exists (revoked 2026-09-08): `dr.sh root` mints one from three unseal
# keys for a DR session; revoke it again with `bao token revoke <token>` when done. Every request
# with it pages OpenBaoRootUsed, and that is intended.
# OpenBao >= 2.6 serves root generation ONLY on the authenticated sys/generate-root-token
# endpoints (the unauthenticated sys/generate-root ones are off by default since 2.5,
# CVE-2026-5807). So this needs a token with sudo on sys/* in the pod's environment: log in
# as OIDC admin first and pass it as BAO_TOKEN. With NO working auth method at all (2026-09-08
# 05:20 CEST lockout), the only way in was the R2 raft snapshot: `dr.sh restore`.
generate_root() {
  echo ">> generate-root from unseal keys"
  local init nonce otp enc
  init=$(kubectl -n openbao exec openbao-0 -- bao operator generate-root -init -format=json)
  nonce=$(echo "$init" | python3 -c 'import sys,json;print(json.load(sys.stdin)["nonce"])')
  otp=$(echo "$init" | python3 -c 'import sys,json;print(json.load(sys.stdin)["otp"])')
  local n=0
  while IFS= read -r k && [ "$n" -lt 3 ]; do
    enc=$(kubectl -n openbao exec openbao-0 -- bao operator generate-root -nonce="$nonce" -format=json "$k" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("encoded_token",""))')
    n=$((n+1))
  done < <(SOPS_KEYS)
  [ -n "$enc" ] || { echo "!! generate-root did not complete" >&2; exit 1; }
  kubectl -n openbao exec openbao-0 -- bao operator generate-root -decode="$enc" -otp="$otp"
}
CALLER_KUBECONFIG="${KUBECONFIG:-}"
export KUBECONFIG="$PWD/kubeconfig.breakglass"
# `bao operator unseal -` sends a literal "-"; sys/unseal with key=- reads the key from stdin
unseal_key() { printf '%s' "$1" | kubectl -n openbao exec -i openbao-0 -- bao write -format=json sys/unseal key=- >/dev/null; }

# No -auto-approve: lesson 1 of INCIDENT 2026-07-23 (a blind apply -replace'd both nodes,
# 34min DB outage). tofu prompts; read the plan.
apply() { (cd tofu && set -a && . ./.env && set +a && tofu init -input=false >/dev/null && tofu apply); }
# Nodes only: the buckets share the state and are prevent_destroy, an untargeted destroy refuses.
destroy() { (cd tofu && set -a && . ./.env && set +a && tofu init -input=false >/dev/null && tofu destroy -target=hcloud_server.node -target=hcloud_firewall.node); }

# Nodes run Talos: no SSH, no shell. The node API (50000) and the kube API (6443) answer on
# the tailnet only (Hetzner firewall: Tailscale UDP 41641 and ICMP; ACL grants both ports to
# the operator). The client certificate comes from the cluster secrets in
# talos/talsecret.sops.yaml (break-glass age key); the Hetzner console is the last resort.
TS_IP() { tailscale status --json | python3 -c "
import sys,json
d=json.load(sys.stdin)
for p in list(d['Peer'].values())+[d['Self']]:
    if p['HostName']=='$1': print(p['TailscaleIPs'][0]); break
"; }
TALOSCONFIG_FILE=talos/clusterconfig/talosconfig
# Renders clusterconfig/ (machine configs and the talosconfig). talhelper decrypts
# talos/talsecret.sops.yaml and talos/talenv.sops.yaml itself: both open with the break-glass
# age key, so SOPS_AGE_KEY_FILE must point at it (the VeraCrypt volume).
talosconfig() {
  [ -n "${SOPS_AGE_KEY_FILE:-}" ] || { echo "!! SOPS_AGE_KEY_FILE=/run/media/veracrypt1/unorouter/sops-age-keys.txt" >&2; exit 1; }
  (cd talos && talhelper genconfig --no-gitignore >/dev/null)
  echo "$TALOSCONFIG_FILE rendered (clusterconfig/ is gitignored; shred it when done)"
}
kubeconfig() {
  local node="${1:-unorouter-node11}" ip; ip=$(TS_IP "$node"); [ -n "$ip" ] || { echo "!! $node not on the tailnet" >&2; exit 1; }
  [ -f "$TALOSCONFIG_FILE" ] || talosconfig
  talosctl --talosconfig "$TALOSCONFIG_FILE" -e "$ip" -n "$ip" kubeconfig kubeconfig.breakglass --force
  # the rendered kubeconfig names the cluster endpoint on the WireGuard mesh; point it at this node's tailnet address
  sed -i "s#https://10\.200\.0\.[0-9]*:6443#https://$ip:6443#" kubeconfig.breakglass
  chmod 600 kubeconfig.breakglass; echo "kubeconfig.breakglass -> $ip (shred -u it when done)"
}

# Read one OpenBao KV field with no Teleport and no operator token: ESO's kubernetes-auth
# role (policy eso-read, secret/*) is exchanged inside the pod for a short token, the value
# comes back on stdout and nothing touches disk. Needs kubeconfig.breakglass (an exec is
# audited as system:admin and pages K8sPodExec, which is the point). Port-forwarding to
# OpenBao is dropped by its network policy, exec is the only in-cluster path.
bao_read() {
  local path="${1:?secret path, e.g. teleport-github}" field="${2:?field}"
  local sat; sat=$(kubectl -n external-secrets create token external-secrets --duration=10m)
  printf '%s\n' "$sat" | kubectl -n openbao exec -i openbao-0 -- sh -c '
    read -r J; export BAO_ADDR=http://127.0.0.1:8200
    T=$(printf "%s" "$J" | bao write -field=token auth/kubernetes/login role=eso jwt=-) || exit 1
    BAO_TOKEN="$T" bao kv get -field='"$field"' secret/'"$path"'; rc=$?
    BAO_TOKEN="$T" bao token revoke -self >/dev/null 2>&1; exit $rc'
}

# The four things a fresh Talos cluster needs before ArgoCD can take over from git: Cilium
# (the nodes are NotReady without a CNI), the local-path StorageClass, CoreDNS, ArgoCD and its root
# app. CoreDNS is an Application in apps/ afterwards; Cilium, local-path and ArgoCD stay hand
# applied from their files here (helm upgrade, kubectl apply -k), on purpose. Runs against the talosctl kubeconfig (kubeconfig.talos or breakglass).
bootstrap() {
  local cil=1.20.1
  helm repo add cilium https://helm.cilium.io/ >/dev/null 2>&1 || true
  helm upgrade --install cilium cilium/cilium --version "$cil" -n kube-system -f infra/cilium/values.yaml
  kubectl -n kube-system rollout status ds/cilium --timeout=180s
  kubectl apply -k infra/local-path
  # Talos ships no CoreDNS (cluster.coreDNS.disabled); ArgoCD cannot fetch git without it
  kubectl apply -f infra/coredns/
  kubectl -n kube-system rollout status deploy/coredns --timeout=120s
  kubectl create namespace argocd 2>/dev/null || true
  kubectl apply -k argocd/ --server-side --force-conflicts
  kubectl -n argocd rollout status deploy/argocd-server --timeout=180s
  kubectl apply -f argocd/root-app.yaml
  echo ">> ArgoCD reconciling from git. Next: ./scripts/dr.sh restore"
}

unseal() {
  echo ">> unsealing OpenBao"
  # a routine pod restart (an upgrade) has no break-glass kubeconfig; use the caller's
  [ -f "$KUBECONFIG" ] || export KUBECONFIG="$CALLER_KUBECONFIG"
  while IFS= read -r k; do unseal_key "$k"; done < <(SOPS_KEYS)
  kubectl -n openbao exec openbao-0 -- bao status | grep Sealed
}

# FULL auto DR restore of a fresh OpenBao: temp-init -> restore snapshot -> restart -> unseal.
restore() {
  local snap=/tmp/openbao-latest.snap
  # Hetzner Object Storage, plain object: the raft snapshot is sealed by the barrier key. OpenBao
  # does not exist yet at this point, so the bucket credential comes from secrets/k8s.sops.yaml
  # (break-glass age key, the same pair the writers use and, since 2026-09-15, the pair in
  # tofu/.env); sops rather than .env so a laptop without .env can still restore.
  echo ">> pull latest snapshot from Hetzner (secrets/k8s.sops.yaml newapi-pg-s3 credential)"
  local ak sk
  read -r ak sk < <(sops -d secrets/k8s.sops.yaml | python3 -c 'import sys,yaml; d=[x for x in yaml.safe_load_all(sys.stdin) if x and x["metadata"]["name"]=="newapi-pg-s3"][0]["stringData"]; print(d["ACCESS_KEY_ID"], d["ACCESS_SECRET_KEY"])')
  [ -n "$ak" ] || { echo "!! could not read the pg-s3 pair from sops" >&2; exit 1; }
  RCLONE_CONFIG_HZ_TYPE=s3 RCLONE_CONFIG_HZ_PROVIDER=Ceph RCLONE_CONFIG_HZ_NO_CHECK_BUCKET=true RCLONE_CONFIG_HZ_REGION=fsn1 \
  RCLONE_CONFIG_HZ_ENDPOINT=https://fsn1.your-objectstorage.com \
  RCLONE_CONFIG_HZ_ACCESS_KEY_ID="$ak" RCLONE_CONFIG_HZ_SECRET_ACCESS_KEY="$sk" \
  rclone copyto "hz:unorouter-backups/openbao-snapshots/latest.snap" "$snap"
  gzip -t "$snap" || { echo "!! $snap is not a valid gzip snapshot" >&2; exit 1; }
  # a truncated/error-body snapshot restored with -force would destroy the vault; real
  # snapshots run ~90KB, an OpenBao JSON error is <1KB
  local size; size=$(stat -c%s "$snap")
  [ "$size" -gt 10240 ] || { echo "!! $snap is only $size bytes -- refusing to restore. Pull a timestamped snapshot from openbao-snapshots/ instead." >&2; exit 1; }
  echo ">> temp-init to enable restore"
  local tmp; tmp=$(kubectl -n openbao exec openbao-0 -- bao operator init -key-shares=1 -key-threshold=1 -format=json)
  local tkey trt; tkey=$(echo "$tmp" | python3 -c 'import sys,json;print(json.load(sys.stdin)["unseal_keys_b64"][0])')
  trt=$(echo "$tmp" | python3 -c 'import sys,json;print(json.load(sys.stdin)["root_token"])')
  unseal_key "$tkey"
  # Over exec stdin, checked by hash inside the pod: a 450 KB stdin once broke mid-stream
  # (2026-09-08) and the restore then ran on an empty file, so the copy is verified before
  # restore touches it. Snapshots are ~90 KB; if this ever fails on size, stage the file with
  # a Job that mounts data-openbao-0 (no SSH on Talos).
  local sum; sum=$(sha256sum "$snap" | cut -d' ' -f1)
  kubectl -n openbao exec -i openbao-0 -- sh -c "cat > /openbao/data/latest.snap && echo '$sum  /openbao/data/latest.snap' | sha256sum -c - >/dev/null" < "$snap" \
    || { echo "!! snapshot copy into the pod failed the hash check" >&2; exit 1; }
  echo ">> restore -force"
  # token via stdin, not argv: exec args land in the apiserver audit log + pod process table
  printf '%s\n' "$trt" | kubectl -n openbao exec -i openbao-0 -- \
    sh -c 'read -r BAO_TOKEN && export BAO_TOKEN && bao operator raft snapshot restore -force /openbao/data/latest.snap && rm -f /openbao/data/latest.snap'
  echo ">> restart pod (raft loads clean only after restart)"
  kubectl -n openbao delete pod openbao-0 --wait=true >/dev/null
  # wait for the StatefulSet to recreate the pod object before `kubectl wait` can watch it
  for _ in $(seq 30); do kubectl -n openbao get pod openbao-0 >/dev/null 2>&1 && break; sleep 2; done
  kubectl -n openbao wait --for=condition=Ready pod/openbao-0 --timeout=180s
  unseal
  echo ">> resync ESO (self-healing auth, no reconfigure)"
  kubectl -n external-secrets rollout restart deploy/external-secrets >/dev/null
  echo ">> DONE. Then: tsh login --proxy=teleport.unorouter.com"
}

cmd="${1:?usage: dr.sh <ips|apply|destroy|bootstrap|talosconfig|kubeconfig|unseal|restore|root>}"
shift
root() { generate_root; }
bao-read() { bao_read "$@"; }
"$cmd" "$@"
