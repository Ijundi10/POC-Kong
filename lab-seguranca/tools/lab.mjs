// Ferramenta do laboratorio de seguranca (JWK, mTLS, JWE). Node >= 22, so stdlib.
// Roda dentro de um container node (ver lab-seguranca/run.sh):
//   node lab.mjs keys            gera chaves e .lab/kong-base.json (key sets, keys, CA, consumers)
//   node lab.mjs upload-schema   envia plugins/bradesco-auth/schema.lua ao Konnect
//   node lab.mjs echo            backend de eco (devolve metodo, headers e hash do body)
//   node lab.mjs test            bateria de testes (roda do IP confiavel, papel do App Gateway)
//   node lab.mjs spoof           header de certificado forjado vindo de IP nao confiavel
//   node lab.mjs appgw           ponta a ponta pelo Application Gateway com TLS mutuo (ARO)
'use strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';

const LAB = process.env.LAB_DIR || '/w/.lab';
const PLUGIN_DIR = process.env.PLUGIN_DIR || '/w/plugins/bradesco-auth';
const KONG = process.env.KONG_URL || 'http://kong:8000';
const CA_ID = process.env.CA_ID || '6f1c1a52-6a0e-4c4f-9a3e-2b1f6c0b7e01';
const TAG = 'lab-seguranca';

const ISS_A = 'https://idp-a.lab.bradesco';
const ISS_B = 'https://idp-b.lab.bradesco';
const ISS_X = 'https://idp-desconhecido.lab';
const ORG = 'bradesco-openapi';

// Mesma regra do plugin (key_set_name): o Konnect so aceita [0-9a-zA-Z.-_~] no nome.
const keySetName = (iss) => iss.replace(/^https?:\/\//, '').replace(/[^0-9A-Za-z.\-_~]/g, '~');

const keyFile = (n) => path.join(LAB, 'keys', `${n}.pem`);
const readPem = (f) => fs.readFileSync(path.join(LAB, f), 'utf8');

// ---------------------------------------------------------------- chaves
function ensureKey(name, type) {
  const f = keyFile(name);
  if (!fs.existsSync(f)) {
    fs.mkdirSync(path.dirname(f), { recursive: true });
    const opts = type === 'ec' ? { namedCurve: 'P-256' } : { modulusLength: 2048 };
    const { privateKey } = crypto.generateKeyPairSync(type, opts);
    fs.writeFileSync(f, privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
  }
  return crypto.createPrivateKey(fs.readFileSync(f));
}

function publicJwk(priv, kid, extra) {
  const jwk = crypto.createPublicKey(priv).export({ format: 'jwk' });
  return JSON.stringify(Object.assign({ kid }, jwk, extra));
}

function keysCmd() {
  const a26 = ensureKey('idp-a-2026', 'rsa');
  const a27 = ensureKey('idp-a-2027', 'rsa');
  const b26 = ensureKey('idp-b-2026', 'ec');
  ensureKey('intruso', 'rsa');
  const jwe = ensureKey('jwe-2026', 'rsa');
  const jwePriv = JSON.stringify(Object.assign({ kid: 'jwe-2026', use: 'enc', alg: 'RSA-OAEP-256' },
    jwe.export({ format: 'jwk' })));

  const state = {
    _format_version: '3.0',
    _info: { select_tags: [TAG] },
    // O nome do key set sai do iss: e assim que o plugin acha a chave do emissor.
    key_sets: [{ name: keySetName(ISS_A) }, { name: keySetName(ISS_B) }, { name: 'jwe-bradesco' }],
    keys: [
      { name: 'idp-a-2026', kid: 'a-2026', set: { name: keySetName(ISS_A) }, jwk: publicJwk(a26, 'a-2026', { use: 'sig', alg: 'RS256' }) },
      { name: 'idp-a-2027', kid: 'a-2027', set: { name: keySetName(ISS_A) }, jwk: publicJwk(a27, 'a-2027', { use: 'sig', alg: 'RS256' }) },
      { name: 'idp-b-2026', kid: 'b-2026', set: { name: keySetName(ISS_B) }, jwk: publicJwk(b26, 'b-2026', { use: 'sig', alg: 'ES256' }) },
      // Chave PRIVADA (o gateway decifra). No banco: referencia de vault ({vault://azure-kv/...}).
      { name: 'jwe-2026', kid: 'jwe-2026', set: { name: 'jwe-bradesco' }, jwk: jwePriv },
    ],
    ca_certificates: [{ id: CA_ID, cert: readPem('pki/ca.crt').trim() }],
    // Health probe do Application Gateway (sem autenticacao).
    services: [{ name: 'health', url: 'http://echo:8080/health', routes: [{ name: 'health', paths: ['/health'] }] }],
    consumers: [
      // JWK: consumer achado pelo sub do token
      { username: 'app-mobile', custom_id: 'app-mobile' },
      // mTLS: username = CN do certificado (header-cert-auth); custom_id = clientId
      { username: 'parceiro-mtls-001', custom_id: 'cli-00123' },
      { username: 'parceiro-mtls-002', custom_id: 'cli-00456' },
    ],
  };
  fs.writeFileSync(path.join(LAB, 'kong-base.json'), JSON.stringify(state, null, 2));
  console.log(`ok: ${LAB}/kong-base.json (${state.keys.length} keys, ${state.consumers.length} consumers)`);
}

// ---------------------------------------------------------------- Konnect
async function uploadSchemaCmd() {
  const { KONNECT_PAT, KONNECT_REGION, KONNECT_CP_ID } = process.env;
  if (!KONNECT_PAT || !KONNECT_REGION || !KONNECT_CP_ID) throw new Error('faltam KONNECT_PAT/KONNECT_REGION/KONNECT_CP_ID');
  const base = `https://${KONNECT_REGION}.api.konghq.com/v2/control-planes/${KONNECT_CP_ID}/core-entities/plugin-schemas`;
  const lua_schema = fs.readFileSync(path.join(PLUGIN_DIR, 'schema.lua'), 'utf8');
  const headers = { Authorization: `Bearer ${KONNECT_PAT}`, 'Content-Type': 'application/json' };
  let r = await fetch(base, { method: 'POST', headers, body: JSON.stringify({ lua_schema }) });
  let txt = await r.text();
  // Ja existe: o Konnect responde 400 "name (type: unique) constraint failed".
  if (r.status === 409 || (r.status === 400 && txt.includes('unique'))) {
    r = await fetch(`${base}/bradesco-auth`, { method: 'PUT', headers, body: JSON.stringify({ lua_schema }) });
    txt = await r.text();
  }
  if (!r.ok) throw new Error(`Konnect respondeu ${r.status}: ${txt.slice(0, 500)}`);
  console.log(`ok: schema do bradesco-auth no Konnect (HTTP ${r.status})`);
}

// ---------------------------------------------------------------- backend de eco
function echoCmd() {
  http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = Buffer.concat(chunks);
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        method: req.method, url: req.url, headers: req.headers,
        body_len: body.length, body_sha256: crypto.createHash('sha256').update(body).digest('hex'),
      }));
    });
  }).listen(8080, () => console.log('echo :8080'));
}

// ---------------------------------------------------------------- tokens
const b64u = (x) => Buffer.from(typeof x === 'string' ? x : JSON.stringify(x)).toString('base64url');

function jws({ alg = 'RS256', kid, key, claims, hmacSecret }) {
  const header = { alg, typ: 'JWT' };
  if (kid) header.kid = kid;
  const input = `${b64u(header)}.${b64u(claims)}`;
  let sig = '';
  if (alg === 'none') sig = '';
  else if (alg === 'HS256') sig = crypto.createHmac('sha256', hmacSecret).update(input).digest('base64url');
  else if (alg === 'ES256') sig = crypto.sign('sha256', Buffer.from(input), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  else if (alg === 'PS256') sig = crypto.sign('sha256', Buffer.from(input), { key, padding: crypto.constants.RSA_PKCS1_PSS_PADDING, saltLength: 32 }).toString('base64url');
  else sig = crypto.sign('sha256', Buffer.from(input), key).toString('base64url');
  return `${input}.${sig}`;
}

// JWE compacto: RSA-OAEP(-256) + A256GCM, carregando um JWS (token aninhado).
function jwe(payload, pubKey, kid, alg = 'RSA-OAEP-256') {
  const header = { alg, enc: 'A256GCM', kid, cty: 'JWT' };
  const protectedB64 = b64u(header);
  const cek = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const ek = crypto.publicEncrypt({ key: pubKey, padding: crypto.constants.RSA_PKCS1_OAEP_PADDING,
    oaepHash: alg === 'RSA-OAEP-256' ? 'sha256' : 'sha1' }, cek);
  const c = crypto.createCipheriv('aes-256-gcm', cek, iv);
  c.setAAD(Buffer.from(protectedB64, 'ascii'));
  const ct = Buffer.concat([c.update(payload, 'utf8'), c.final()]);
  return [protectedB64, ek.toString('base64url'), iv.toString('base64url'), ct.toString('base64url'),
    c.getAuthTag().toString('base64url')].join('.');
}

// Formato do header x-client-cert, igual ao configurado no header-cert-auth.
const CERT_HEADER_FORMAT = process.env.CERT_HEADER_FORMAT || 'url_encoded';

function certInfo(name) {
  const pem = readPem(`pki/${name}.crt`);
  const x = new crypto.X509Certificate(pem);
  const header = CERT_HEADER_FORMAT === 'url_encoded' ? encodeURIComponent(pem) : x.raw.toString('base64');
  return { pem, header, x5t: crypto.createHash('sha256').update(x.raw).digest('base64url'),
    key: fs.existsSync(path.join(LAB, `pki/${name}.key`)) ? readPem(`pki/${name}.key`) : undefined };
}

// HTTP(S) com certificado de cliente opcional (o fetch do Node nao apresenta certificado).
function send(req) {
  const u = new URL((req.base || KONG) + req.path);
  if (u.protocol === 'http:') {
    return fetch(u, { method: req.method || 'GET', headers: req.headers || {}, body: req.body, signal: AbortSignal.timeout(15000) })
      .then(async (r) => ({ status: r.status, text: await r.text() }));
  }
  return new Promise((resolve, reject) => {
    const r = https.request({ hostname: u.hostname, port: u.port || 443, path: u.pathname + u.search,
      method: req.method || 'GET', headers: req.headers || {}, rejectUnauthorized: false,
      cert: req.tls && req.tls.cert, key: req.tls && req.tls.key, timeout: 15000 }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, text: Buffer.concat(chunks).toString() }));
    });
    r.on('timeout', () => r.destroy(new Error('timeout')));
    r.on('error', reject);
    if (req.body) r.write(req.body);
    r.end();
  });
}

function claimsBase(over = {}) {
  const now = Math.floor(Date.now() / 1000);
  return Object.assign({ iss: ISS_A, sub: 'app-mobile', iat: now, exp: now + 300, jti: crypto.randomUUID(),
    scp: 'openapi.contas contas.read', org: ORG }, over);
}

// ---------------------------------------------------------------- testes
let pass = 0, fail = 0;
// Status esperado vindo do ambiente: numero HTTP ou "ERR" (sem resposta HTTP).
function expectedFromEnv(name, dflt) {
  const v = process.env[name];
  if (!v) return dflt;
  return /^\d+$/.test(v) ? Number(v) : v;
}
const results = [];
async function check(id, desc, expected, req, verify) {
  let status = 'ERR', detail = '', body;
  try {
    const r = await send(req);
    status = r.status;
    const txt = r.text;
    try { body = JSON.parse(txt); } catch { body = txt; }
    if (status !== expected) detail = typeof body === 'object' ? (body.message || '') : String(body).slice(0, 80);
  } catch (e) { detail = e.message; }
  let ok = status === expected;
  if (ok && verify) {
    const v = verify(body);
    if (v !== true) { ok = false; detail = v; }
  }
  ok ? pass++ : fail++;
  results.push({ id, desc, expected, status, ok, detail });
  console.log(`${ok ? '  OK   ' : '  FALHA'} ${id.padEnd(4)} ${desc.padEnd(64)} ${String(status).padStart(3)}${ok ? '' : ` (esperado ${expected}) ${detail}`}`);
  return body;
}

const bearer = (t) => ({ Authorization: `Bearer ${t}` });
const hdr = (b, name) => (b && b.headers ? b.headers[name] : undefined);
function expectHeaders(map) {
  return (b) => {
    for (const [k, v] of Object.entries(map)) {
      if (hdr(b, k) !== v) return `${k}=${hdr(b, k)} (esperado ${v})`;
    }
    return true;
  };
}

async function testCmd() {
  const kA26 = ensureKey('idp-a-2026', 'rsa');
  const kA27 = ensureKey('idp-a-2027', 'rsa');
  const kB26 = ensureKey('idp-b-2026', 'ec');
  const kIntruso = ensureKey('intruso', 'rsa');
  const kJwe = crypto.createPublicKey(ensureKey('jwe-2026', 'rsa'));
  const pubA26Pem = crypto.createPublicKey(kA26).export({ type: 'spki', format: 'pem' });
  const tokA = (over, kid = 'a-2026', key = kA26, alg = 'RS256') => jws({ alg, kid, key, claims: claimsBase(over) });
  const now = Math.floor(Date.now() / 1000);

  console.log('\n== Modelo JWK (API contas: escopo da API openapi.contas + escopo do metodo)');
  await check('J1', 'sem token', 401, { path: '/contas/123/saldo' });
  await check('J2', 'emissor A (RS256, kid a-2026) com escopos e org', 200, { path: '/contas/123/saldo', headers: bearer(tokA()) },
    expectHeaders({ 'x-tipo-autenticacao': 'JWK', 'x-client-id': 'app-mobile', 'x-consumer-username': 'app-mobile',
      'x-token-issuer': ISS_A, 'x-authenticated-subject': 'app-mobile' }));
  await check('J3', 'emissor B (ES256, outra chave achada pelo iss)', 200,
    { path: '/contas/123/saldo', headers: bearer(jws({ alg: 'ES256', kid: 'b-2026', key: kB26, claims: claimsBase({ iss: ISS_B }) })) });
  await check('J4', 'rotacao: emissor A com a chave nova (kid a-2027)', 200, { path: '/contas/123/saldo', headers: bearer(tokA({}, 'a-2027', kA27)) });
  await check('J5', 'scp como array JSON (mesmo efeito)', 200,
    { path: '/contas/123/saldo', headers: bearer(tokA({ scp: ['openapi.contas', 'contas.read'] })) });
  await check('J6', 'emissor sem chave cadastrada', 401, { path: '/contas/123/saldo', headers: bearer(tokA({ iss: ISS_X })) });
  await check('J7', 'kid desconhecido para o emissor', 401, { path: '/contas/123/saldo', headers: bearer(tokA({}, 'a-1999')) });
  await check('J8', 'assinado por chave nao cadastrada (kid a-2026 forjado)', 401,
    { path: '/contas/123/saldo', headers: bearer(tokA({}, 'a-2026', kIntruso)) });
  await check('J9', 'ataque HS256 usando a chave publica como segredo', 401,
    { path: '/contas/123/saldo', headers: bearer(jws({ alg: 'HS256', kid: 'a-2026', hmacSecret: pubA26Pem, claims: claimsBase() })) });
  await check('J10', 'alg=none', 401, { path: '/contas/123/saldo', headers: bearer(jws({ alg: 'none', kid: 'a-2026', claims: claimsBase() })) });
  await check('J11', 'expirado (exp ha 2 min)', 401, { path: '/contas/123/saldo', headers: bearer(tokA({ iat: now - 600, exp: now - 120 })) });
  await check('J12', 'expirado ha 10 s (dentro da tolerancia de 30 s)', 200, { path: '/contas/123/saldo', headers: bearer(tokA({ exp: now - 10 })) });
  await check('J13', 'nbf no futuro', 401, { path: '/contas/123/saldo', headers: bearer(tokA({ nbf: now + 600 })) });
  await check('J14', 'sem o escopo da API (openapi.contas)', 403, { path: '/contas/123/saldo', headers: bearer(tokA({ scp: 'contas.read' })) });
  await check('J15', 'PUT limites so com contas.read', 403,
    { path: '/contas/123/limites', method: 'PUT', headers: { ...bearer(tokA()), 'Content-Type': 'application/json' }, body: '{"limite":1000}' });
  const putBody = '{"limite":1000,"moeda":"BRL"}';
  await check('J16', 'PUT limites com contas.write: body e headers preservados', 200,
    { path: '/contas/123/limites', method: 'PUT', body: putBody,
      headers: { ...bearer(tokA({ scp: 'openapi.contas contas.write' })), 'Content-Type': 'application/json', 'X-Canal': 'mobile' } },
    (b) => b.body_sha256 === crypto.createHash('sha256').update(putBody).digest('hex') && hdr(b, 'x-canal') === 'mobile'
      && hdr(b, 'authorization') ? true : 'body/headers alterados');
  await check('J17', 'claim extra: org de outra organizacao', 403, { path: '/contas/123/saldo', headers: bearer(tokA({ org: 'outra-org' })) });
  await check('J18', 'sub sem consumer cadastrado', 401, { path: '/contas/123/saldo', headers: bearer(tokA({ sub: 'app-fantasma' })) });
  await check('J19', 'X-Client-Id forjado pelo cliente e sobrescrito', 200,
    { path: '/contas/123/saldo', headers: { ...bearer(tokA()), 'X-Client-Id': 'admin' } }, expectHeaders({ 'x-client-id': 'app-mobile' }));

  console.log('\n== Modelo mTLS (API pagamentos: certificado em x-client-cert + cnf.x5t#S256 no token)');
  const c1 = certInfo('parceiro-mtls-001'), c2 = certInfo('parceiro-mtls-002');
  const cSem = certInfo('parceiro-sem-cadastro'), cOutraCa = certInfo('parceiro-outra-ca');
  const tokM = (over) => tokA(Object.assign({ sub: 'cli-00123', scp: 'openapi.pagamentos pagamentos.write', cnf: { 'x5t#S256': c1.x5t } }, over));
  const pagBody = '{"valor":10.5,"chave_destino":"x@y.com"}';
  const pag = (headers, body = pagBody) => ({ path: '/pagamentos', method: 'POST', body, headers: { 'Content-Type': 'application/json', ...headers } });

  await check('M1', 'certificado + token vinculado (cnf) ao certificado', 200, pag({ ...bearer(tokM()), 'x-client-cert': c1.header }),
    (b) => {
      const e = expectHeaders({ 'x-tipo-autenticacao': 'mTLS', 'x-client-id': 'cli-00123', 'x-consumer-username': 'parceiro-mtls-001',
        'x-authenticated-subject': 'cli-00123' })(b);
      if (e !== true) return e;
      if (hdr(b, 'x-client-cert') !== c1.header) return 'x-client-cert nao chegou intacto ao backend';
      return b.body_sha256 === crypto.createHash('sha256').update(pagBody).digest('hex') ? true : 'body alterado';
    });
  await check('M2', 'cnf com o thumbprint de "#S256" escrito "x5t#256"', 200,
    pag({ ...bearer(tokM({ cnf: { 'x5t#256': c1.x5t } })), 'x-client-cert': c1.header }));
  await check('M3', 'token de outro certificado (cnf nao bate)', 401, pag({ ...bearer(tokM({ cnf: { 'x5t#S256': c2.x5t } })), 'x-client-cert': c1.header }));
  await check('M4', 'token sem cnf', 401, pag({ ...bearer(tokM({ cnf: undefined })), 'x-client-cert': c1.header }));
  await check('M5', 'sem o header x-client-cert', 401, pag(bearer(tokM())));
  await check('M6', 'certificado de outra CA', 401, pag({ ...bearer(tokM({ cnf: { 'x5t#S256': cOutraCa.x5t } })), 'x-client-cert': cOutraCa.header }));
  await check('M7', 'certificado da CA certa, cliente nao cadastrado', 401,
    pag({ ...bearer(tokM({ cnf: { 'x5t#S256': cSem.x5t } })), 'x-client-cert': cSem.header }));
  await check('M8', 'token (sub) de outro cliente com o certificado certo', 403,
    pag({ ...bearer(tokM({ sub: 'cli-00456' })), 'x-client-cert': c1.header }));
  await check('M9', 'sem escopo do metodo (pagamentos.write)', 403,
    pag({ ...bearer(tokM({ scp: 'openapi.pagamentos' })), 'x-client-cert': c1.header }));
  // header-cert-auth (nativo) 3.16.0.2: com base64_encoded, erro do x509.new vira 500;
  // com url_encoded (formato do Application Gateway) responde 401.
  const m10 = CERT_HEADER_FORMAT === 'url_encoded' ? 401 : 500;
  await check('M10', `certificado lixo no header (${CERT_HEADER_FORMAT}: ${m10})`, m10,
    pag({ ...bearer(tokM()), 'x-client-cert': 'bm90LWEtY2VydA==' }));

  console.log('\n== JWE (API cartoes: token cifrado, aberto pelo jwe-decrypt antes do bradesco-auth)');
  const inner = tokA({ scp: 'openapi.cartoes cartoes.read' });
  await check('E1', 'JWE RSA-OAEP/A256GCM com JWS dentro', 200, { path: '/cartoes/1', headers: bearer(jwe(inner, kJwe, 'jwe-2026', 'RSA-OAEP')) },
    expectHeaders({ 'x-tipo-autenticacao': 'JWK', 'x-client-id': 'app-mobile' }));
  await check('E2', 'JWE cifrado para outra chave', 403,
    { path: '/cartoes/1', headers: bearer(jwe(inner, crypto.createPublicKey(kIntruso), 'jwe-2026', 'RSA-OAEP')) });
  await check('E3', 'JWE valido com JWS de assinatura forjada', 401,
    { path: '/cartoes/1', headers: bearer(jwe(tokA({ scp: 'openapi.cartoes cartoes.read' }, 'a-2026', kIntruso), kJwe, 'jwe-2026', 'RSA-OAEP')) });
  await check('E4', 'JWE valido sem o escopo do metodo', 403,
    { path: '/cartoes/1', headers: bearer(jwe(tokA({ scp: 'openapi.cartoes' }), kJwe, 'jwe-2026', 'RSA-OAEP')) });
  // Comportamento do jwe-decrypt (nativo) na 3.16.0.2:
  await check('E5', 'JWS sem cifrar (jwe-decrypt strict responde 400)', 400, { path: '/cartoes/1', headers: bearer(inner) });
  await check('E6', 'JWE RSA-OAEP-256 (nao suportado na 3.16.0.2: 500)', 500,
    { path: '/cartoes/1', headers: bearer(jwe(inner, kJwe, 'jwe-2026', 'RSA-OAEP-256')) });

  finish();
}

function finish() {
  console.log(`\nResultado: ${pass} OK, ${fail} falha(s)`);
  try { fs.writeFileSync(path.join(LAB, 'resultado-testes.json'), JSON.stringify(results, null, 2)); } catch { /* volume so leitura (pod) */ }
  process.exitCode = fail ? 1 : 0;
}

async function spoofCmd() {
  // Mesmo pedido do M1, mas de um IP fora de trusted_ips: o header-cert-auth
  // (secure_source=true) nao pode confiar no x-client-cert.
  const kA26 = ensureKey('idp-a-2026', 'rsa');
  const c1 = certInfo('parceiro-mtls-001');
  const t = jws({ alg: 'RS256', kid: 'a-2026', key: kA26,
    claims: claimsBase({ sub: 'cli-00123', scp: 'openapi.pagamentos pagamentos.write', cnf: { 'x5t#S256': c1.x5t } }) });
  // SPOOF_EXPECT: 403 (secure_source barra), 200 (IP confiavel: header aceito) ou
  // ERR (conexao barrada antes, ex.: NetworkPolicy).
  const exp = expectedFromEnv('SPOOF_EXPECT', 403);
  console.log(`\n== Header de certificado forjado por quem nao e o balanceador (${KONG})`);
  await check('S1', `mesmo pedido do M1 vindo de outro ponto (esperado ${exp})`, exp,
    { path: '/pagamentos', method: 'POST', body: '{}', headers: { ...bearer(t), 'x-client-cert': c1.header, 'Content-Type': 'application/json' } });
  process.exitCode = fail ? 1 : 0;
}

// Ponta a ponta no desenho do banco: cliente com certificado -> App Gateway (TLS
// mutuo, rewrite do certificado para x-client-cert) -> Route -> Kong.
//   APPGW_URL=https://<ip>  ROUTE_URL=https://<host-da-route>  ROUTE_EXPECT=200|403
async function appgwCmd() {
  const APPGW = process.env.APPGW_URL, ROUTE = process.env.ROUTE_URL;
  if (!APPGW) throw new Error('defina APPGW_URL');
  const kA26 = ensureKey('idp-a-2026', 'rsa');
  const c1 = certInfo('parceiro-mtls-001'), c2 = certInfo('parceiro-mtls-002');
  const cSem = certInfo('parceiro-sem-cadastro'), cOutraCa = certInfo('parceiro-outra-ca');
  const tls = (c) => ({ cert: c.pem, key: c.key });
  const tok = (c, over) => jws({ alg: 'RS256', kid: 'a-2026', key: kA26, claims: claimsBase(Object.assign(
    { sub: 'cli-00123', scp: 'openapi.pagamentos pagamentos.write', cnf: { 'x5t#S256': c.x5t } }, over)) });
  const pag = (extra) => Object.assign({ base: APPGW, path: '/pagamentos', method: 'POST', body: '{"valor":1}',
    headers: { 'Content-Type': 'application/json' } }, extra);

  console.log(`\n== Application Gateway com TLS mutuo (${APPGW})`);
  await check('A1', 'health pelo App Gateway (HTTPS + certificado)', 200, { base: APPGW, path: '/health', tls: tls(c1) });
  const b = await check('A2', 'parceiro 001: certificado no TLS + token vinculado', 200,
    pag({ tls: tls(c1), headers: { 'Content-Type': 'application/json', ...bearer(tok(c1)) } }),
    expectHeaders({ 'x-tipo-autenticacao': 'mTLS', 'x-client-id': 'cli-00123', 'x-consumer-username': 'parceiro-mtls-001' }));
  const recebido = hdr(b, 'x-client-cert');
  if (recebido) {
    console.log(`       x-client-cert que chegou ao backend (${recebido.length} chars): ${recebido.slice(0, 70)}...`);
    console.log(`       contem "-----BEGIN"? ${recebido.includes('-----BEGIN')}  contem "%"? ${recebido.includes('%')}  quebras de linha? ${/[\r\n]/.test(recebido)}`);
  }
  await check('A3', 'sem certificado de cliente (App Gateway barra)', 400, pag({ headers: { 'Content-Type': 'application/json', ...bearer(tok(c1)) } }));
  await check('A4', 'certificado de outra CA (App Gateway barra)', 400,
    pag({ tls: tls(cOutraCa), headers: { 'Content-Type': 'application/json', ...bearer(tok(cOutraCa)) } }));
  await check('A5', 'certificado 001 + header x-client-cert forjado com o 002', 401,
    pag({ tls: tls(c1), headers: { 'Content-Type': 'application/json', 'x-client-cert': c2.header, ...bearer(tok(c2, { sub: 'cli-00456' })) } }));
  await check('A6', 'certificado da CA certa, cliente nao cadastrado', 401,
    pag({ tls: tls(cSem), headers: { 'Content-Type': 'application/json', ...bearer(tok(cSem)) } }));
  await check('A7', 'token de outro certificado (cnf do 002) com o certificado 001', 401,
    pag({ tls: tls(c1), headers: { 'Content-Type': 'application/json', ...bearer(tok(c2)) } }));
  await check('A8', 'API JWK pelo mesmo listener (certificado ignorado)', 200,
    { base: APPGW, path: '/contas/1/saldo', tls: tls(c1), headers: bearer(jws({ alg: 'RS256', kid: 'a-2026', key: kA26, claims: claimsBase() })) });

  if (ROUTE) {
    const exp = expectedFromEnv('ROUTE_EXPECT', 200);
    console.log(`\n== Contornando o App Gateway: Route direto com header forjado (${ROUTE})`);
    await check('R1', `x-client-cert forjado direto na Route (esperado ${exp})`, exp,
      pag({ base: ROUTE, headers: { 'Content-Type': 'application/json', 'x-client-cert': c1.header, ...bearer(tok(c1)) } }));
  }
  finish();
}

const cmd = process.argv[2];
const cmds = { keys: keysCmd, 'upload-schema': uploadSchemaCmd, echo: echoCmd, test: testCmd, spoof: spoofCmd, appgw: appgwCmd };
if (!cmds[cmd]) { console.error(`uso: node lab.mjs ${Object.keys(cmds).join('|')}`); process.exit(2); }
Promise.resolve(cmds[cmd]()).catch((e) => { console.error(`ERRO: ${e.message}`); process.exit(1); });
