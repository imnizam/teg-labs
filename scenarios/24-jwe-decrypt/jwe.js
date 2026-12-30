#!/usr/bin/env node
// Build test tokens for scenario 24 with Node's built-in crypto (no packages).
//   node jwe.js jwt  <rsa-private.pem> '<claims json>'   -> signed JWT (RS256)
//   node jwe.js jwe  <rsa-public.pem>  '<plaintext>'     -> compact JWE (RSA-OAEP + A256GCM)
//   node jwe.js jwks <rsa-key.pem>                       -> JWKS with the public key (one line)
const crypto = require('crypto');
const fs = require('fs');
const b64u = (b) => Buffer.from(b).toString('base64url');
const [mode, keyFile, input] = process.argv.slice(2);
const key = fs.readFileSync(keyFile);

if (mode === 'jwt') {
  const now = Math.floor(Date.now() / 1000);
  const claims = { iat: now, exp: now + 300, ...JSON.parse(input) };
  const signingInput = b64u(JSON.stringify({ alg: 'RS256', typ: 'JWT' })) + '.' + b64u(JSON.stringify(claims));
  const sig = crypto.sign('RSA-SHA256', Buffer.from(signingInput), key);
  console.log(signingInput + '.' + b64u(sig));
} else if (mode === 'jwe') {
  const header = b64u(JSON.stringify({ alg: 'RSA-OAEP', enc: 'A256GCM', cty: 'JWT' }));
  const cek = crypto.randomBytes(32);
  // JOSE RSA-OAEP = OAEP with SHA-1 and MGF1-SHA-1
  const encKey = crypto.publicEncrypt({ key, padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha1' }, cek);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', cek, iv);
  cipher.setAAD(Buffer.from(header, 'ascii'));
  const ct = Buffer.concat([cipher.update(Buffer.from(input)), cipher.final()]);
  console.log([header, b64u(encKey), b64u(iv), b64u(ct), b64u(cipher.getAuthTag())].join('.'));
} else if (mode === 'jwks') {
  const jwk = crypto.createPublicKey(key).export({ format: 'jwk' });
  console.log(JSON.stringify({ keys: [{ ...jwk, alg: 'RS256', use: 'sig', kid: 'demo-issuer' }] }));
} else {
  console.error('usage: jwe.js jwt|jwe|jwks <key.pem> [input]'); process.exit(1);
}
