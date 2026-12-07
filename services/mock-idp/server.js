// IdP mock (OAuth2 client_credentials + OIDC discovery + JWKS) da pre-POC.
//
// Existe para exercitar a "validacao de JWK" citada pelo Bradesco: o Kong
// (plugin openid-connect, auth_methods=bearer) busca o discovery e o JWKS
// daqui e valida a assinatura RS256 dos tokens localmente, sem introspection.
//
// IMPORTANTE (ativo-ativo em 2 AROs): o token emitido num cluster precisa ser
// aceito no outro. Por isso a chave privada vem de um Secret (gerado UMA vez
// por scripts/05-deploy-backend.sh e aplicado nos dois clusters) e o ISSUER e
// o mesmo nome DNS interno nos dois lados. Sem chave montada, o processo gera
// uma chave efemera e avisa no log -- serve so para teste local.
'use strict';

const http = require('http');
const crypto = require('crypto');
const fs = require('fs');

const PORT = parseInt(process.env.PORT || '8080', 10);
const ISSUER = (process.env.ISSUER || `http://localhost:${PORT}`).replace(/\/$/, '');
const AUDIENCE = process.env.AUDIENCE || 'kong-poc';
const TOKEN_TTL = parseInt(process.env.TOKEN_TTL_SECONDS || '3600', 10);
const KEY_FILE = process.env.SIGNING_KEY_FILE || '/etc/mock-idp/signing.key';
// Formato: client_id:client_secret:escopo1 escopo2,client2:secret2:escopo
const CLIENTS_RAW = process.env.CLIENTS || 'app-mobile:app-mobile-secret:contas.read pix.write,parceiro-x:parceiro-x-secret:contas.read';

const clients = {};
for (const entry of CLIENTS_RAW.split(',')) {
  const [id, secret, scopes] = entry.split(':');
  if (id && secret) clients[id.trim()] = { secret: secret.trim(), scopes: (scopes || '').trim() };
}

let privateKey;
if (fs.existsSync(KEY_FILE)) {
  privateKey = crypto.createPrivateKey(fs.readFileSync(KEY_FILE));
  console.log(`mock-idp: chave de assinatura carregada de ${KEY_FILE}`);
} else {
  ({ privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 }));
  console.warn('mock-idp: AVISO -- sem chave montada, gerando chave EFEMERA (tokens nao valem em outro pod/cluster)');
}
const publicJwk = crypto.createPublicKey(privateKey).export({ format: 'jwk' });
// kid = thumbprint RFC 7638 (estavel enquanto a chave for a mesma)
const thumb = crypto.createHash('sha256')
  .update(JSON.stringify({ e: publicJwk.e, kty: publicJwk.kty, n: publicJwk.n }))
  .digest('base64url');
const jwk = Object.assign({}, publicJwk, { kid: thumb, use: 'sig', alg: 'RS256' });

function b64url(obj) {
  return Buffer.from(JSON.stringify(obj)).toString('base64url');
}

function signJwt(payload) {
  const header = { alg: 'RS256', typ: 'JWT', kid: jwk.kid };
  const input = `${b64url(header)}.${b64url(payload)}`;
  const sig = crypto.sign('RSA-SHA256', Buffer.from(input), privateKey).toString('base64url');
  return `${input}.${sig}`;
}

function send(res, status, body, headers) {
  const payload = JSON.stringify(body);
  res.writeHead(status, Object.assign({ 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }, headers || {}));
  res.end(payload);
}

function readBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => { data += c; if (data.length > 65536) req.destroy(); });
    req.on('end', () => resolve(data));
  });
}

function parseClientAuth(req, form) {
  const auth = req.headers.authorization || '';
  if (auth.toLowerCase().startsWith('basic ')) {
    const [id, secret] = Buffer.from(auth.slice(6), 'base64').toString('utf8').split(':');
    return { id: decodeURIComponent(id || ''), secret: decodeURIComponent(secret || '') };
  }
  return { id: form.get('client_id') || '', secret: form.get('client_secret') || '' };
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');

  if (url.pathname === '/health') return send(res, 200, { status: 'UP' });

  if (url.pathname === '/.well-known/openid-configuration') {
    return send(res, 200, {
      issuer: ISSUER,
      jwks_uri: `${ISSUER}/jwks`,
      token_endpoint: `${ISSUER}/token`,
      response_types_supported: ['token'],
      grant_types_supported: ['client_credentials'],
      subject_types_supported: ['public'],
      id_token_signing_alg_values_supported: ['RS256'],
      token_endpoint_auth_methods_supported: ['client_secret_basic', 'client_secret_post'],
    }, { 'Cache-Control': 'public, max-age=300' });
  }

  if (url.pathname === '/jwks') {
    return send(res, 200, { keys: [jwk] }, { 'Cache-Control': 'public, max-age=300' });
  }

  if (url.pathname === '/token' && req.method === 'POST') {
    const form = new URLSearchParams(await readBody(req));
    if (form.get('grant_type') !== 'client_credentials') {
      return send(res, 400, { error: 'unsupported_grant_type' });
    }
    const { id, secret } = parseClientAuth(req, form);
    const client = clients[id];
    if (!client || client.secret !== secret) return send(res, 401, { error: 'invalid_client' });

    const requested = (form.get('scope') || client.scopes).split(' ').filter(Boolean);
    const allowed = client.scopes.split(' ');
    const scope = requested.filter((s) => allowed.includes(s)).join(' ');
    const now = Math.floor(Date.now() / 1000);
    const token = signJwt({
      iss: ISSUER, sub: id, aud: AUDIENCE, client_id: id, scope,
      iat: now, nbf: now, exp: now + TOKEN_TTL, jti: crypto.randomUUID(),
    });
    return send(res, 200, { access_token: token, token_type: 'Bearer', expires_in: TOKEN_TTL, scope });
  }

  return send(res, 404, { error: 'not_found' });
});

server.keepAliveTimeout = 65000;
server.listen(PORT, () => console.log(`mock-idp ouvindo em ${PORT} (issuer=${ISSUER}, kid=${jwk.kid}, clients=${Object.keys(clients).join(',')})`));
process.on('SIGTERM', () => server.close(() => process.exit(0)));
