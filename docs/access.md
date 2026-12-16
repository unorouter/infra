# Access and break-glass

Daily work is a named, expiring session. The one standing credential on a laptop is the operator
talosconfig, held for break glass. Data only moves through
these Teleport routes; `kubectl exec`, `port-forward` and `logs` are not a way to reach data. A missing
route gets added to `infra/teleport-app-access/values.yaml` with its network paths both ways. Every
session is in the Teleport audit, and `TeleportAppSessionByOther` / `TeleportDbAdminSession` post the
ones not opened by the operator.

| Need | How | Expires |
| --- | --- | --- |
| kubectl | `KUBECONFIG=~/.kube/teleport-unorouter.yaml` (user unit `tsh-kube`: `tsh proxy kube --port 18443 unorouter`) | 12 h |
| Postgres | `tsh db login newapi-pg --db-user dbadmin\|reader --db-name newapi`, then `tsh db connect newapi-pg`; bot DB read only via `tsh db connect bot-pg --db-user reader --db-name unorouter-bot-db` | 12 h |
| Internal APIs | `tsh proxy app <name> --port <local>` as user units: `newapi` 13000 (gateway admin API, new-api-sync), `bot` 14000, `uno-import` 14100, `s3` 19443 (TCP, TLS end to end), `redis-0..2` 16379 to 16381 (TCP, `unoredis` picks the master) | 12 h |
| OpenBao | `./scripts/bao.sh login` (reader) or `login admin` (writes); trades the Teleport session for a token via `auth/jwt-teleport` (bound to the `kube-admin` Teleport role); `BAO_ADDR=http://127.0.0.1:18200` (unit `tsh-openbao`) | 24 h / 1 h |
| Logs | `logcli` with `LOKI_ADDR=http://127.0.0.1:18300/api/datasources/proxy/uid/loki` (unit `tsh-grafana`); Teleport audits each query as you | 12 h |
| Node | `talosctl -n <tailnet ip> dashboard\|logs\|etcd status`, `TALOSCONFIG=talos/clusterconfig/talosconfig` (rendered, never committed) | 1 year |
| Ops UIs | argocd / openbao / grafana.unorouter.com through Teleport App Access, GitHub SSO | 12 h |

Re-login: `tsh login --proxy=teleport.unorouter.com:443 --auth=github --browser=none`, open the
printed URL, `systemctl --user restart tsh-kube tsh-openbao tsh-grafana`. Without Teleport,
OpenBao still logs in through Dex: `bao login -method=oidc role=admin|reader` (GitHub team
`unorouter:admins`).

The `admin` policy lives only in OpenBao: `path "*" { capabilities = ["create", "read",
"update", "patch", "delete", "list", "sudo"] }`. Without `patch`, `bao kv patch` silently
falls back to reading the whole secret and writing it back, which races a concurrent writer.

## Break-glass (Teleport, GitHub or Dex down)

Every path is account-free and pages on use.

- Cluster: `./scripts/dr.sh kubeconfig [node]` asks a node for an admin kubeconfig over the
  Talos API into `kubeconfig.breakglass` (`system:admin`, every request fires `K8sSecretRead` /
  `K8sPodExec`). `shred -u` it when done.
- OpenBao, one value: `./scripts/dr.sh bao-read <path> <field>` reads a KV field through ESO's
  kubernetes-auth role inside the pod, nothing on disk, pages `K8sPodExec`. This recovers the
  Teleport connector secret when SSO is down.
- OpenBao, full: `./scripts/dr.sh root` needs an authenticated sudo token, so it only works
  while some login works; a true lockout is `dr.sh restore`.
- No Tailscale: temporary Hetzner firewall rule for 50000 from your IP and `talosctl -e <public
  ip>`, or the Hetzner console (Talos shows its dashboard, no login); netcup SCP console for the
  VPS boxes.
- Offline (VeraCrypt volume plus Bitwarden): unseal keys, tailnet lock disablement secrets, the
  break-glass sops age key, the Hetzner operator SSH key. None of it is in OpenBao, so a sealed
  or destroyed vault stays recoverable.

**sops has two keys.** The daily one (OpenBao `secret/sops-age`, `. scripts/bao.sh sops`) opens
the Cloudflare edge rules and `talos/talenv.sops.yaml`. The break-glass one is offline only and the
sole recipient of `secrets/break-glass.sops.yaml` and
`talos/talsecret.sops.yaml`.

**Tailnet** `2-don.github` (a different GitHub account than the org's `0-don`, on purpose).
Tailnet Lock on: a device added by someone else's login is inert until signed from this
laptop, the only signer. Manual device approval. The ACL lives in the console only (Access controls): the
operator reaches `tag:node` on 6443 and 50000 and `tag:ops` on 22, nothing else. No host has an `authorized_keys` entry.
`tag:ops` carries the node attribute `ssh-behavior-v2`: without it tailscaled runs every SSH
command with no PAM session and no login uid, invisible to auditd. With it commands go
through `su -l` (netcup's `/etc/pam.d/su-l` sets the login uid) and every program a session
runs is recorded (auditd key `session_exec`, shipped by `netcup-journal`, arguments redacted).

## Teleport

Auth and proxy in [infra/teleport](../infra/teleport), the app/db/kube agent in
[infra/teleport-app-access](../infra/teleport-app-access). GitHub team to roles in
`infra/teleport/resources/`: `admins` access, auditor, kube-admin, newapi-db-reader,
newapi-db-admin and bot-db-reader (no `editor`), `readonly` auditor plus kube-viewer plus newapi-db-reader,
`debuggers` pods in `services` only. `kube-admin` maps to the Kubernetes group
`teleport-admins`, bound to cluster-admin in `kube-admin-rbac.yaml`: deleting that binding
revokes it, which `system:masters` never allowed.

- Audit shows the agent SA with `impersonatedUser: <github login>`; every `kubectl exec` is a
  recorded session. Local `tctl`: `~/.local/bin/tctl --auth-server=teleport.unorouter.com:443`
  (the auth container is distroless). It reads (`auditor`); writes are refused, because no
  daily login holds `editor`.
- Roles and the GitHub connector are operator-owned (label `teleport.dev/origin: kubernetes`):
  change them in `resources/` and push. To get `editor` back for a manual fix, add it to the
  `admins` mapping in `github-connector.yaml`, push, `tsh logout && tsh login`, then remove it.
- `tctl get github/github` OMITS `client_secret`; re-applying its output wipes SSO
  (`incorrect_client_credentials`). Rebuild from `resources/github-connector.yaml` plus OpenBao
  `secret/teleport-github`.
- Role changes land in the cert: `tsh logout && tsh login`.
- After an auth restore the operator crash loops on `lock targeting JoinToken:"teleport-operator"
  ... certificate generation mismatch`: `tctl get locks`, `tctl rm lock/<id>`, delete the pod.
- DB access needs the Teleport db-client CA inside CNPG's `clientCASecret` bundle (OpenBao
  `secret/newapi-pg-client-ca`, own CA first, `ca.key` kept). Refresh after any auth rebuild;
  symptom `FATAL: connection requires a valid client certificate`.
- The proxy cert comes from cert-manager and Teleport does not reload it: `rollout restart
  deploy/teleport-proxy` after renewal. The agent identity is Secret
  `teleport-app-access-0-state`: after an auth rebuild scale to 0, delete it, scale to 1.

## Workload secrets

ESO has two stores. `vault-platform` (OpenBao role `eso`, all of `secret/*`) serves every
namespace except `services` and `uno-import`. Those two take ExternalSecrets from app repos and
get `vault-backend` (role `eso-apps`, policy `eso-apps-read`), which reads only the paths that
policy lists. A new app secret path goes into `eso-apps-read` first (`./scripts/bao.sh login
admin`, `bao policy write`), or its ExternalSecret answers permission denied. In `databases`
an app repo may create only CNPG kinds (`infra/databases/app-scope.yaml`).
