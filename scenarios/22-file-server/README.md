# 22 – Static files served by Envoy

`files.api-gateway.demo/site/...` is answered **by Envoy itself** from files on the Envoy pods' disk, with no backend pod:
a landing page, a stylesheet, a status JSON, an OpenAPI document. `/api/...` on the same host still goes to the API backend.

TEG feature: the `file-server` filter of TEG's built-in `composer` module, with the files delivered by **TEG auto-mount**.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `file-server` (built into the TEG Envoy image) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **13/13 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| `GET /site/` | `index.html` (directory index), `text/html; charset=utf-8` |
| `GET /site/style.css`, `/site/status.json`, `/site/openapi.yaml` | 200 with `text/css`, `application/json`, `application/yaml` |
| `GET /site/missing.txt` | 404 |
| `Range: bytes=0-14` | 206 |
| `HEAD /site/status.json` | 200 with `content-length`, `accept-ranges: bytes` |
| `GET /site/../../../../etc/passwd` (sent as-is) | 404: traversal is blocked |
| `GET /api/hello` | 200 from the echo backend |

## How it works

1. The files are keys of ConfigMap `platform/site-files`, labelled for TEG auto-mount and targeted at Gateway `platform/eg`.
   TEG mounts it into the Envoy pods at `/etc/teg/auto-mounts/site-files/`.
2. The `file-server` filter on route `site` maps the request prefix `/site` to that directory (`path_mappings`), with `directory_index_files` and a `content_types` table by extension.
3. The route still needs a `backendRef` (Gateway API requires one); the filter answers before the router uses it.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `files-demo`, the files (auto-mount ConfigMap in `platform`), echo backend, routes `/site` and `/api`, file-server policy |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

TEG enterprise edition (composer in the Envoy image) and the platform build (`kubectl apply -k scenarios/00-quickstart`).

## Deploy

```bash
kubectl apply -f scenarios/22-file-server/app.yaml
kubectl -n platform rollout status deploy/eg      # the auto-mount adds a volume: Envoy pods roll
```

## Test

```bash
./scenarios/22-file-server/test.sh
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/22-file-server/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. Files auto-mounted into Envoy, policy accepted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # ConfigMap site-files mounted into the Envoy pods of Gateway eg by TEG auto-mount
    $ kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="site-files")]}{.name}{" <- configmap "}{.configMap.name}{end}'
    | teg-auto-mount-eb64cc2ff0db <- configmap site-files
  PASS site-files mounted (got site-files)

    # file-server policy on the /site route
    $ kubectl -n files-demo get envoyextensionpolicy file-server -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  "}{.spec.dynamicModule[0].config.path_mappings[0].request_path_prefix}{" -> "}{.spec.dynamicModule[0].config.path_mappings[0].file_path_prefix}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | file-server  /site -> /etc/teg/auto-mounts/site-files  Accepted=True

1. Envoy serves the files

    # /site/ returns the directory index (index.html)
    $ curl -D - https://files.api-gateway.demo/site/
    | HTTP/2 200 
    | content-type: text/html; charset=utf-8
    | <!doctype html>
    | <html><head><title>API Gateway Demo</title><link rel="stylesheet" href="style.css"></head>
    | <body><h1>Served by Envoy</h1><p>This page comes from TEG's file-server extension.</p></body></html>

    # /site/ returns the directory index (index.html)
    $ curl -o /dev/null -w "%{http_code}" https://files.api-gateway.demo/site/
  PASS GET /site/ (index) (got 200)
  PASS index content type (got text/html; charset=utf-8)
  PASS style.css (got text/css)
  PASS status.json (got application/json)
  PASS openapi.yaml (got application/yaml)

    # The JSON file's content
    $ curl https://files.api-gateway.demo/site/status.json
    | {"status": "ok", "served_by": "envoy file-server"}
  PASS status.json served by Envoy (got envoy file-server)
  PASS no backend echo in the reply (got no)

2. HTTP details

    # Missing file
    $ curl -o /dev/null -w "%{http_code}" https://files.api-gateway.demo/site/missing.txt
  PASS GET /site/missing.txt (got 404)

    # Range request: first 15 bytes
    $ curl -H "Range: bytes=0-14" -o /dev/null -w "%{http_code}" https://files.api-gateway.demo/site/index.html
  PASS Range: bytes=0-14 (got 206)

    # HEAD
    $ curl -I -o /dev/null -w "%{http_code}" https://files.api-gateway.demo/site/status.json
  PASS HEAD /site/status.json (got 200)

    # Path traversal attempt, sent as-is (curl would normally clean up ../)
    $ curl --path-as-is -o /dev/null -w "%{http_code}" https://files.api-gateway.demo/site/../../../../etc/passwd
  PASS GET /site/../../../etc/passwd (got 404)

3. Other paths still go to the API backend
  PASS GET /api/hello reaches the backend (got echo)

13 passed, 0 failed
```

## Notes

- **Good for small, slow-changing files** (status and maintenance pages, specs, `/.well-known/` documents). A ConfigMap is limited to 1 MiB, and every added or removed auto-mount rolls the Envoy pods. Large static sites belong on object storage or a CDN.
- **No caching headers are set.** Add `Cache-Control` with a `ResponseHeaderModifier` on the route ([06](../06-header-manipulation)) if browsers should cache.
- **A maintenance switch:** point the whole host at a route with this filter during an outage, and the Gateway keeps answering with a static page while the backend is down.

## Clean up

```bash
kubectl delete -f scenarios/22-file-server/app.yaml
```
