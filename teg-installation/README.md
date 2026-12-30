# Tetrate Enterprise Gateway (TEG) installation

This folder has everything you need to install Tetrate Enterprise Gateway for Envoy (TEG) on a Kubernetes cluster.
It lives in [github.com/imnizam/teg-labs](https://github.com/imnizam/teg-labs), which is also the Git repo Argo CD reads from.
Both install methods use the TEG Helm chart vendored in
[`charts/teg-envoy-gateway-helm`](charts/teg-envoy-gateway-helm), with the same settings.
To see the vendored version, run `grep '^version:' charts/teg-envoy-gateway-helm/Chart.yaml`.

TEG is built on Envoy Gateway. The chart installs the Envoy Gateway controller (as a subchart) plus
`teg-envoy-gateway`, a Redis instance for rate limiting, the `teg` GatewayClass and the `teg-envoy-proxy` EnvoyProxy.

| Method | When to use it | Scripts |
|--------|----------------|---------|
| **A. GitOps with Argo CD** (recommended) | Shared or long-lived clusters: Git is the source of truth, and Argo CD shows drift | `argocd-install.sh` → `teg-gitops-install.sh` |
| **B. Helm** | Quick labs, or clusters where you don't want Argo CD | `teg-helm-install.sh` |

Use one method per cluster. Don't install TEG and open-source Envoy Gateway on the same
cluster: they share `envoy-gateway-system`, the CRDs and the controller name. Both scripts refuse to run if they find the other one.

| File | Purpose |
|------|---------|
| `argocd-install.sh` | Installs Argo CD and logs the `argocd` CLI in |
| `teg-gitops-install.sh` | Creates the pull secret (enterprise editions), then the `teg-gitops` Argo CD Application that points at `teg-installation/charts/teg-envoy-gateway-helm` |
| `teg-helm-install.sh` | Creates the pull secret (enterprise editions), applies CRDs, then runs `helm upgrade --install` |
| `upgrade-chart.sh` | Replaces the vendored chart with another TEG version (changes only the repo, not the cluster) |
| `lib.sh` | Shared helpers for the two install scripts (edition selection, pull secrets, conflict checks) |
| `values/enterprise.yaml`, `values/fips.yaml` | Image and pull-secret settings for each enterprise edition |
| `charts/teg-envoy-gateway-helm/` | TEG Helm chart, pulled from `oci://docker.io/tetrate/teg-envoy-gateway-helm` |

## Editions

There is one chart for every edition ([docs](https://docs.tetrate.io/envoy-gateway/installation/editions)).
You choose the edition by which images the chart uses. Both scripts take it from `TEG_EDITION`.

| `TEG_EDITION` | Images from | Credentials | Phone home | Values file |
|---------------|-------------|-------------|------------|-------------|
| `community` (default) | `docker.io/tetrate`, `docker.io/envoyproxy` | None | Always on | none (chart defaults) |
| `enterprise` | `tetrate-envoy-gateway.containers.dl.tetrate.io` | `TEG_USER` / `TEG_PASS` | Off (opt in) | `values/enterprise.yaml` |
| `fips` | `fips-containers.teg.tetratelabs.com` (control plane is amd64 only) | `TEG_USER` / `TEG_PASS` | Off (opt in) | `values/fips.yaml` |

Your Tetrate representative gives you the enterprise username and password.

**Pull secrets.** For `enterprise` and `fips`, the scripts create the pull secret
(`teg-enterprise-creds` or `tetrate-fips-creds`) with `kubectl`. It is never committed to Git.
The proxies run in each Gateway's namespace (see [Proxy placement](#proxy-placement)), so the secret must exist in those namespaces too.
The scripts create it in `envoy-gateway-system` and in each namespace listed in `TEG_GATEWAY_NAMESPACES` (default `platform`).
To add a Gateway namespace later, re-run the script with that namespace in `TEG_GATEWAY_NAMESPACES`.
If you leave out `TEG_USER` / `TEG_PASS`, the scripts reuse the secrets that already exist.

To opt in to phone home on an enterprise edition, set `phoneHome.enabled: true` in its values file.

## Prerequisites

- `kubectl` pointed at the target cluster (`kubectl config current-context`)
- Method A: the `argocd` CLI (`brew install argocd`). The teg-labs repo is public, so Argo CD needs no Git credentials. A GitHub personal access token is needed only if you point `REPO_URL` at a private fork.
- Method B: `helm` 3 (`brew install helm`)

## Method A: GitOps with Argo CD

Argo CD reads the chart from `https://github.com/imnizam/teg-labs.git` (branch `main`, path `teg-installation/charts/teg-envoy-gateway-helm`),
not from your working copy. Commit and push `teg-installation/` before you sync.

```bash
cd teg-installation

# 1. Install Argo CD (skip this if it's already installed)
./argocd-install.sh
# For a private fork instead: REPO_URL=<fork-url> GITHUB_PAT=<token> ./argocd-install.sh

# 2. Create the TEG Application (pick one)
./teg-gitops-install.sh                                                  # community
TEG_EDITION=enterprise TEG_USER=<user> TEG_PASS=<pass> ./teg-gitops-install.sh
TEG_EDITION=fips       TEG_USER=<user> TEG_PASS=<pass> ./teg-gitops-install.sh

# 3. Sync it. The sync policy is manual, so nothing is applied until you do this.
argocd app sync teg-gitops
argocd app wait teg-gitops --health --timeout 300

# 4. Verify
kubectl -n envoy-gateway-system get pods   # envoy-gateway, envoy-ratelimit, teg-envoy-gateway, teg-redis
kubectl get gatewayclass teg
```

The Argo CD UI is at https://localhost:8080 (user `admin`; `argocd-install.sh` prints the password).

The Application adds the edition's values file with `valueFiles: [../../values/<edition>.yaml]`.
The path is relative to the chart directory and stays inside the repo, which Argo CD allows.
Because the edition files live outside the vendored chart, `upgrade-chart.sh` doesn't overwrite them.

### Options for `teg-gitops-install.sh`

| Variable | Default | Meaning |
|----------|---------|---------|
| `TEG_EDITION` | `community` | `community`, `enterprise` or `fips` |
| `TEG_USER` / `TEG_PASS` | empty | Tetrate registry credentials (enterprise editions) |
| `TEG_GATEWAY_NAMESPACES` | `platform` | Space-separated Gateway namespaces that get the pull secret |
| `ARGOCD_NAMESPACE` | `argocd` | Namespace where Argo CD runs |
| `REPO_URL` | `https://github.com/imnizam/teg-labs.git` | Git repo Argo CD reads from |
| `TARGET_REVISION` | `main` | Branch, tag or commit |

### Options for `argocd-install.sh`

| Variable | Default | Meaning |
|----------|---------|---------|
| `ARGOCD_VERSION` | `v3.6.7` | Argo CD release to install |
| `ARGOCD_NAMESPACE` | `argocd` | Namespace for Argo CD |
| `ARGOCD_PORT` | `8080` | Local port for the UI/API port-forward |
| `ARGOCD_EXPOSE` | `portforward` | `portforward` or `loadbalancer` |
| `REPO_URL` | `https://github.com/imnizam/teg-labs.git` | Git repo to register with Argo CD |
| `GITHUB_USER` | `imnizam` | Git username for `REPO_URL` |
| `GITHUB_PAT` | empty | Personal access token; the repo is registered only if set (not needed for the public repo) |

### Day-2 operations (Argo CD)

- **Upgrade:** see [Upgrading TEG](#upgrading-teg).
- **Change config:** edit `values/<edition>.yaml` (or the chart), commit, push, then run `argocd app sync teg-gitops`.
- **Switch edition:** re-run `teg-gitops-install.sh` with the new `TEG_EDITION` (and credentials), then sync.
- **Auto-sync:** `argocd app set teg-gitops --sync-policy automated --auto-prune --self-heal`

### Uninstall (Argo CD)

```bash
argocd app delete teg-gitops --cascade   # removes TEG
kubectl delete namespace envoy-gateway-system
```

## Method B: Helm

```bash
cd teg-installation

# 1. Install TEG (pick one; re-run to upgrade)
./teg-helm-install.sh                                                  # community
TEG_EDITION=enterprise TEG_USER=<user> TEG_PASS=<pass> ./teg-helm-install.sh
TEG_EDITION=fips       TEG_USER=<user> TEG_PASS=<pass> ./teg-helm-install.sh

# 2. Verify
kubectl -n envoy-gateway-system get pods
helm -n envoy-gateway-system status teg
```

For the enterprise edition, the script runs roughly the following:

```bash
kubectl -n envoy-gateway-system create secret docker-registry teg-enterprise-creds \
  --docker-server=tetrate-envoy-gateway.containers.dl.tetrate.io \
  --docker-username=<user> --docker-password=<pass>          # also in each TEG_GATEWAY_NAMESPACES
kubectl apply --server-side -R -f charts/teg-envoy-gateway-helm/charts/gateway-helm/charts/crds/crds
kubectl apply --server-side -R -f charts/teg-envoy-gateway-helm/crds
helm upgrade --install teg charts/teg-envoy-gateway-helm \
  --namespace envoy-gateway-system --create-namespace \
  --values values/enterprise.yaml \
  --set gateway-helm.config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
  --wait --timeout 5m
```

### Options for `teg-helm-install.sh`

| Variable | Default | Meaning |
|----------|---------|---------|
| `TEG_EDITION` | `community` | `community`, `enterprise` or `fips` |
| `TEG_USER` / `TEG_PASS` | empty | Tetrate registry credentials (enterprise editions) |
| `TEG_GATEWAY_NAMESPACES` | `platform` | Space-separated Gateway namespaces that get the pull secret |
| `TEG_RELEASE` | `teg` | Helm release name |

The namespace is always `envoy-gateway-system`. The chart hard-codes the Redis URL
`teg-redis.envoy-gateway-system.svc.cluster.local`, so the scripts don't let you change it.

### Day-2 operations (Helm)

- **Upgrade:** see [Upgrading TEG](#upgrading-teg).
- **Change config:** edit `values/<edition>.yaml`, then re-run `./teg-helm-install.sh` with the same `TEG_EDITION`.
- **See what is deployed:** `helm -n envoy-gateway-system get values teg` and `helm -n envoy-gateway-system history teg`
- **Roll back:** `helm -n envoy-gateway-system rollback teg <revision>`

### Uninstall (Helm)

```bash
helm uninstall teg -n envoy-gateway-system
kubectl delete namespace envoy-gateway-system
```

`helm uninstall` leaves the CRDs in place. Delete them separately only when no Gateway API resources are left on the cluster.

## Upgrading TEG

`upgrade-chart.sh` takes only the target version. It pulls that chart from `oci://docker.io/tetrate/teg-envoy-gateway-helm`,
checks that it renders with this repo's settings for all three editions, and replaces `charts/teg-envoy-gateway-helm`.
It doesn't touch any cluster.

```bash
cd teg-installation

# 1. Swap the vendored chart (the leading 'v' is optional)
./upgrade-chart.sh v1.11.0

# 2. Update the enterprise image tags in values/enterprise.yaml and values/fips.yaml
#    from https://docs.tetrate.io/envoy-gateway/installation/editions
#    (for example, chart v1.10.1 uses teg-envoy-gateway:v1.10.1.3 and envoy:distroless-v1.10.1.1)

# 3a. Argo CD: commit, push and sync
git add charts values
git commit -m "Upgrade TEG chart to v1.11.0"
git push
argocd app sync teg-gitops

# 3b. Helm: re-run the install script with the same edition
TEG_EDITION=<edition> ./teg-helm-install.sh
```

**CRDs:** the chart has two CRD folders. `charts/gateway-helm/charts/crds/crds/` holds the Gateway API and Envoy Gateway CRDs,
and `crds/` holds the TEG CRDs. Helm installs CRDs on first install but never upgrades them,
so `teg-helm-install.sh` applies both folders with `kubectl apply --server-side` on every run.
Argo CD applies CRDs on every sync, so the GitOps method needs no extra step.

## Proxy placement

Both methods set `gateway-helm.config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace`.
In the TEG chart, Envoy Gateway settings sit under the `gateway-helm:` subchart key.
The controllers run in `envoy-gateway-system`. The Envoy proxy pods for each Gateway run in that Gateway's
own namespace, for example in `platform` for Gateway `platform/eg`. For enterprise editions,
those namespaces need the pull secret (see [Editions](#editions)). If you change this setting, change it in both install scripts and in `upgrade-chart.sh`.

## Next step

Run the [quickstart](../scenarios/00-quickstart/README.md) to deploy the shared Gateway `platform/eg` (GatewayClass `teg`) and a sample backend,
then any of the [scenarios](../README.md#scenarios).
TEG creates the `teg` GatewayClass, linked to the `teg-envoy-proxy` EnvoyProxy (enterprise image); the quickstart's Gateway uses it and merges its own settings on top.
