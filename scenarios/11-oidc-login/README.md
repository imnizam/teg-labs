# 11 – Put an application behind a login page (OIDC with Keycloak)

`https://oidc.api-gateway.demo` (HTTPS) is protected by an OpenID Connect login. The application itself has no login code: Envoy does it.
- A browser without a session is sent to the Keycloak login page, and comes back logged in.
- The backend receives the user's identity in headers.
- `/admin` is limited to users whose token carries `tier=premium`.
- API clients that already send a bearer token skip the login page.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Identity provider | Keycloak 26.8.4 (dev mode), its own instance in namespace `oidc-idp` |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **13/13 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| Browser, no session | **302** to the Keycloak login page (authorization-code flow with PKCE) |
| Log in as alice | Back to the page first requested, with session cookies. The backend sees `X-User: alice`, `X-Tier: premium` and the access token |
| `/admin` as alice (premium) / bob (basic) | **200** / **403** |
| API call with a valid `Authorization: Bearer` header, no cookies | **200**, no redirect |
| API call with a forged bearer token | **401** |
| `/logout` | Cookies cleared, browser sent to Keycloak's logout. The next request starts a new login |

## How it works

```
 browser ──► oidc.api-gateway.demo ──► Envoy (oauth2 filter) ──302──► Keycloak login page
    ▲                                                                  │ user logs in
    └──────── 302 + session cookies ◄── Envoy swaps the code ◄── /oauth2/callback?code=…
                                         for tokens (in-cluster)
```

The SecurityPolicy ([`app.yaml`](app.yaml)) combines three Envoy Gateway features:

```yaml
oidc:                                   # login: the oauth2 filter
  provider:
    issuer: https://login.api-gateway.demo:8443/realms/demo
    authorizationEndpoint: …/protocol/openid-connect/auth        # browser
    tokenEndpoint: http://keycloak.oidc-idp.svc.cluster.local:8080/…/token   # Envoy, in-cluster
    endSessionEndpoint: …/protocol/openid-connect/logout
  clientID: oidc-client
  clientSecret: {name: oidc-client-secret}
  redirectURL: https://oidc.api-gateway.demo/oauth2/callback
  logoutPath: /logout
  forwardAccessToken: true              # backend gets "Authorization: Bearer <access token>"
  passThroughAuthHeader: true           # requests that already carry a bearer token skip the login
  cookieNames: {suffix: oidc-demo}      # same cookie names on / and /admin: one login for both
jwt:                                    # validate that access token, copy claims to headers
  providers:
    - issuer: https://login.api-gateway.demo:8443/realms/demo
      audiences: [api-gateway-demo]
      remoteJWKS: {uri: http://keycloak…/certs, cacheDuration: 60s}
      claimToHeaders: [{claim: preferred_username, header: x-user}, {claim: tier, header: x-tier}]
authorization:                          # /admin policy only
  defaultAction: Deny
  rules: [{action: Allow, principal: {jwt: {provider: keycloak, claims: [{name: tier, values: [premium]}]}}}]
```

- **Login (`oidc`).** Envoy's oauth2 filter handles the redirect, the callback, the code-for-token exchange (with PKCE), refresh and logout. It keeps the tokens in encrypted, `HttpOnly`, `Secure` cookies.
- **Identity (`jwt`).** With `forwardAccessToken`, the access token goes upstream as a bearer token. The jwt filter, which runs after the oauth2 filter, validates it and turns claims into headers.
  The same jwt provider validates bearer tokens from API clients (`passThroughAuthHeader`).
- **Authorization.** `/admin` is a separate HTTPRoute with its own SecurityPolicy. It has the same login settings plus a rule on the `tier` claim.
  Shared cookie names (`cookieNames.suffix`) let one login session work on both routes.

**Keycloak is not published on the internet.** Envoy Gateway requires an `https://` issuer, so Keycloak serves HTTPS itself on port 8443, with the shared `*.api-gateway.demo` certificate, as `https://login.api-gateway.demo:8443`.
Browsers reach it through `kubectl port-forward` plus a hosts entry. Envoy uses the in-cluster Service on plain HTTP for the code exchange and JWKS.
Because all four provider URLs are given explicitly, Envoy Gateway never needs to fetch the discovery document from the browser-only address.

## Files

| File | Purpose |
|------|---------|
| [`keycloak-setup.sh`](keycloak-setup.sh) | Keycloak in `oidc-idp` with realm `demo` (alice/premium, bob/basic), the confidential client `oidc-client`, random admin password and client secret (stored in Secrets, kept across re-runs) |
| [`app.yaml`](app.yaml) | Namespace `oidc-demo`, echo backend, HTTPRoutes `app` (`/`) and `admin` (`/admin`), SecurityPolicies `login` and `admin-login` |
| [`test.sh`](test.sh) | Simulates a browser with curl and a cookie jar: login form, callback, cookies, authorization, bearer pass-through, logout |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.
`keycloak-setup.sh` copies the wildcard certificate Secret from `platform` into `oidc-idp`.

## Deploy

```bash
./scenarios/11-oidc-login/keycloak-setup.sh      # about 1-2 minutes until Keycloak is ready
kubectl apply -f scenarios/11-oidc-login/app.yaml
```

## Test

```bash
./scenarios/11-oidc-login/test.sh
```

### Try it in a browser

1. Trust the demo CA `scenarios/00-quickstart/certs/ca.crt` in your browser or OS keychain.
2. Map both names in `/etc/hosts`: the app to the Gateway's load balancer IP, the login page to your machine.
   ```bash
   GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
   echo "$(dig +short $GW | head -1) oidc.api-gateway.demo"   # add this line to /etc/hosts
   echo "127.0.0.1 login.api-gateway.demo"                    # and this one
   ```
3. Start the port-forward and open the app:
   ```bash
   kubectl -n oidc-idp port-forward svc/keycloak 8443:8443
   open https://oidc.api-gateway.demo/hello
   ```
4. Log in as `alice` / `alice` or `bob` / `bob`. Try `/admin`, then `/logout`.

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/11-oidc-login/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Keycloak is private: reach it through a port-forward

    # The test's 'browser' reaches Keycloak's login page through this port-forward
    $ kubectl -n oidc-idp port-forward svc/keycloak 18443:8443 &

    # login.api-gateway.demo:8443 is sent to 127.0.0.1:18443 with --connect-to (a browser would use /etc/hosts)

1. Without a session, the app redirects to the Keycloak login page

    # Open the app with an empty cookie jar
    $ curl -c $JAR_ALICE -b $JAR_ALICE -o /dev/null -D - https://oidc.api-gateway.demo/hello
    | HTTP/2 302 
    | https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/auth?client_id=oidc-client&code_challenge=Mup_dQkZTNP0a2M9-KSdAyVHmaiL94CuXamG
    | set-cookie: CodeVerifier-oidc-demo
    | set-cookie: OauthNonce-oidc-demo
  PASS 302 to Keycloak's authorization endpoint (got 302 https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/auth)
  PASS PKCE is used (code_challenge in the URL) (got yes)

2. Log in as alice (tier=premium)

    # Load the login page and find the form's action URL
    $ curl --connect-to login.api-gateway.demo:8443:127.0.0.1:18443 --cacert $CA_CERT -c $JAR_ALICE -b $JAR_ALICE "https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/auth?client_id=oid..."
    | form action: https://login.api-gateway.demo:8443/realms/demo/login-actions/authenticate?session_code=h7xypzkpHEzbqsoEDpAiZB...

    # Submit username and password, like the browser does
    $ curl --connect-to login.api-gateway.demo:8443:127.0.0.1:18443 --cacert $CA_CERT -c $JAR_ALICE -b $JAR_ALICE -D - --data-urlencode username=alice --data-urlencode password=alice https://login.api-gateway.demo:8443/realms/demo/login-actions/authenti...
    | HTTP/2 302 
    | location: https://oidc.api-gateway.demo/oauth2/callback?state=eyJ1cmwiOiJodHRwczovL29pZGMuYXBpLWdhdGV3YXkuZGVtby9oZWxsby...
  PASS Keycloak redirects back to /oauth2/callback with a code (got yes)

    # Follow the redirect: Envoy exchanges the code for tokens and sets session cookies
    $ curl -c $JAR_ALICE -b $JAR_ALICE -D - "https://oidc.api-gateway.demo/oauth2/callback?state=...&code=..."
    | HTTP/2 302 
    | location: https://oidc.api-gateway.demo/hello
    | set-cookie: OauthHMAC-oidc-demo=nw31x9//bqAGqp9/uKG6tp6BD3SICLKxDphYVU...
    | set-cookie: OauthExpires-oidc-demo=1798616594;path=/;Max-Age=300;secur...
    | set-cookie: AccessToken-oidc-demo=gcm.qnljTaDhncXNuWnsqy5T_-7CW9zazoH6...
    | set-cookie: IdToken-oidc-demo=gcm.urJ3M2MBxjqwTNZfoLdbg7gU8q7vvSIfe6eF...
    | set-cookie: RefreshToken-oidc-demo=gcm.aWR_RsXSayYAs___kC5NHbwyKTr8KBt...
  PASS back to the page first requested (got https://oidc.api-gateway.demo/hello)
  PASS session cookies set (access, ID, refresh token) (got 3)

3. Logged in: the backend gets the user's identity

    # Same request again, now with the session cookies
    $ curl -b $JAR_ALICE https://oidc.api-gateway.demo/hello
    | {"path":"/hello","X-User":"alice","X-Tier":"premium","Authorization":"Bearer eyJhbGciOiJSUzI1Ni..."}
  PASS app answers (got alice)

4. /admin requires tier=premium

    # alice (premium) opens /admin
    $ curl -b $JAR_ALICE -o /dev/null -w "%{http_code}" https://oidc.api-gateway.demo/admin
  PASS alice -> 200 (got 200)

    # log bob (tier=basic) in the same way, in a second cookie jar (commands not repeated)
    # bob opens the app
    $ curl -b $JAR_BOB -o /dev/null -w "%{http_code}" https://oidc.api-gateway.demo/
  PASS bob -> / 200 (got 200)

    # bob opens /admin
    $ curl -D - -b $JAR_BOB https://oidc.api-gateway.demo/admin
    | HTTP/2 403 
    | RBAC: access denied
  PASS bob -> /admin 403 (got 403)

5. API clients: a bearer token skips the login redirect

    # alice's access token (as the backend saw it), sent as a header, no cookies
    $ curl -H "Authorization: Bearer $TOKEN" -o /dev/null -w "%{http_code}" https://oidc.api-gateway.demo/api/orders
  PASS valid bearer token -> 200 (got 200)

    # A forged bearer token is rejected, not redirected
    $ curl -H "Authorization: Bearer abc.def.ghi" -o /dev/null -w "%{http_code}" https://oidc.api-gateway.demo/api/orders
  PASS invalid bearer token -> 401 (got 401)

6. Logout

    # /logout clears the session cookies and sends the browser to Keycloak's logout
    $ curl -b $JAR_ALICE -c $JAR_ALICE -o /dev/null -D - https://oidc.api-gateway.demo/logout
    | HTTP/2 302 
    | https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/logout?id_token_hint=eyJhbGciOiJSUzI1N...
    | set-cookie: AccessToken-oidc-demo=deleted; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT
  PASS redirect to Keycloak end-session endpoint (got https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/logout)

    # The app again, with what is left in the cookie jar
    $ curl -b $JAR_ALICE -o /dev/null -w "%{http_code}" https://oidc.api-gateway.demo/hello
  PASS after logout: back to the login redirect (got 302)

13 passed, 0 failed
```

## Notes

- **API vs browser requests.** Without a session, every request gets a 302 to the login page, including API calls with no token.
  For single-page apps and XHR, `oidc.denyRedirect` can answer 401 to matching requests (for example by header) instead of redirecting.
- **Keycloak restarts.** Dev-mode Keycloak keeps its data in the pod, so a restart creates new signing keys and ends all sessions.
  `remoteJWKS.cacheDuration: 60s` makes Envoy pick up the new keys quickly. Before that, JWT checks fail with "Jwks doesn't have key to match kid", which happened during testing.
  A production Keycloak uses a database and stable keys.
- **Token cookies are encrypted** by default (`gcm.` prefix), so a stolen cookie doesn't expose the raw token. `disableTokenEncryption` turns this off.
- **Publishing the identity provider.** In production the login page is public, for example `https://login.example.com` routed through the same Gateway. This lab keeps it private on purpose.
- **Refresh.** With `refreshToken: true`, Envoy uses the refresh token to renew an expired access token without sending the user back to the login page.

## Clean up

```bash
kubectl delete -f scenarios/11-oidc-login/app.yaml
kubectl delete namespace oidc-idp
```
