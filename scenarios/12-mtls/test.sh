#!/usr/bin/env bash
# Scenario 12 - mutual TLS, client -> Gateway and Gateway -> backend: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=mtls.api-gateway.demo
C=certs
[[ -f $C/client-a.crt ]] || { echo "Run ./certs.sh first" >&2; exit 1; }
CLIENT_A=(--cert $C/client-a.crt --key $C/client-a.key)
ROGUE=(--cert $C/rogue-client.crt --key $C/rogue-client.key)
field() { echo "$1" | awk -v k="$2:" '$1==k{sub(/^[^:]*: /,""); print; exit}'; }

step "0. Platform: mtls listener with client-certificate validation"
why "The ClientTrafficPolicy that requires client certificates on the mtls listener"
run kubectl -n platform get clienttrafficpolicy mtls-clients -o jsonpath='{.spec.targetRefs[0].sectionName}{" <- client CA: "}{.spec.tls.clientValidation.caCertificateRefs[0].name}{"  Accepted="}{.status.ancestors[0].conditions[0].status}'
why "The certificate Envoy presents to backends, and the BackendTLSPolicy for this backend"
run kubectl -n platform get envoyproxy eg-proxy -o jsonpath='{"Envoy client cert: "}{.spec.backendTLS.clientCertificateRef.name}'
run kubectl -n mtls-demo get backendtlspolicy echo-mtls -o jsonpath='{"backend CA: "}{.spec.validation.caCertificateRefs[0].name}{", hostname: "}{.spec.validation.hostname}{"  Accepted="}{.status.ancestors[0].conditions[0].status}'

step "1. Client -> Gateway: a client certificate is required"
why "No client certificate: the TLS handshake must fail"
cmd curl https://$H/
ERR=$(_hcurl $H / -o /dev/null 2>&1); RC=$?
show "$ERR"
check "rejected during the TLS handshake" "fails" "$([[ $RC -ne 0 ]] && echo fails || echo "succeeds")"
why "Certificate from an untrusted CA"
cmd curl --cert $C/rogue-client.crt --key $C/rogue-client.key https://$H/
ERR=$(_hcurl $H / "${ROGUE[@]}" -o /dev/null 2>&1); RC=$?
show "$ERR"
check "rejected: unknown CA" yes "$([[ $RC -ne 0 && "$ERR" == *"unknown ca"* ]] && echo yes || echo "no ($ERR)")"
why "Certificate signed by the demo client CA"
B=$(hcurl $H / "${CLIENT_A[@]}")
show "$B"
check "accepted" "echo-mtls" "$(field "$B" backend | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//')"

step "2. The backend learns who the client is (X-Forwarded-Client-Cert)"
XFCC=$(field "$B" x-forwarded-client-cert)
check "XFCC carries the client subject" yes "$([[ "$XFCC" == *'Subject="CN=client-a'* ]] && echo yes || echo no)"
check "XFCC carries the client's SPIFFE URI" yes "$([[ "$XFCC" == *'URI=spiffe://api-gateway.demo/client-a'* ]] && echo yes || echo no)"
why "A client trying to inject its own XFCC header"
B2=$(hcurl $H / "${CLIENT_A[@]}" -H 'X-Forwarded-Client-Cert: Subject="CN=admin"')
show "$(field "$B2" x-forwarded-client-cert)"
check "spoofed XFCC replaced by the real one" no "$([[ "$B2" == *'CN=admin'* ]] && echo yes || echo no)"

step "3. Gateway -> backend: TLS, and Envoy presents its own certificate"
check "backend connection uses TLS" TLSv1.3 "$(field "$B" tls)"
check "backend verified Envoy's client certificate" "CN=envoy-gateway,O=API Gateway Demo SUCCESS" "$(field "$B" peer_cert_subject) $(field "$B" peer_cert_verify)"
why "Call the backend directly from a pod without a client certificate: nginx must refuse"
cmd kubectl run mtls-probe -n mtls-demo --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- -sk https://echo-mtls.mtls-demo:8443/
DIRECT=$(kubectl run mtls-probe -n mtls-demo --rm -i --restart=Never --quiet --image=curlimages/curl:8.11.1 -- -sk --max-time 10 https://echo-mtls.mtls-demo:8443/ 2>/dev/null)
show "$(echo "$DIRECT" | grep -o '<title>[^<]*</title>' | head -1)"
check "backend rejects callers without a certificate" yes "$([[ "$DIRECT" == *"No required SSL certificate"* ]] && echo yes || echo "no")"

step "4. Other applications on :443 are unaffected"
why "tls.api-gateway.demo (wildcard listener) still works without a client certificate"
check "other host, no client cert -> 200" 200 "$(code tls.api-gateway.demo /)"
why "Connection opened for tls.api-gateway.demo (no client cert), request for $H: no bypass"
cmd curl --connect-to "tls.api-gateway.demo:443:${GATEWAY_HOST}:443" -H "Host: $H" https://tls.api-gateway.demo/
check "mtls host not served on the wildcard listener -> 404" 404 "$(curl -sS --max-time 10 --cacert "${CA_CERT}" --connect-to "tls.api-gateway.demo:443:${GATEWAY_HOST}:443" -H "Host: $H" https://tls.api-gateway.demo/ -o /dev/null -w '%{http_code}')"

summary
