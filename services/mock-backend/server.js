// Backend mock da pre-POC Kong / Bradesco.
//
// Servidor Node sem dependencias (so stdlib), pensado para TESTE DE CARGA:
// - roda N workers (modulo cluster) para o backend nao virar gargalo do JMeter;
// - latencia, tamanho de payload e taxa de erro sao configuraveis por env e
//   por query string, para simular o "backend de 200 ms / payload de 10 KB"
//   das premissas de sizing sem rebuild;
// - devolve em headers qual cluster/pod respondeu e ecoa os headers de
//   correlacao/trace que o Kong injeta, para provar propagacao ponta a ponta;
// - keepAliveTimeout MAIOR que o upstream_keepalive_idle_timeout do Kong
//   (60 s): se o backend fechar a conexao antes do Kong, aparecem 502
//   esporadicos sob carga -- armadilha classica de POC de gateway.
'use strict';

const cluster = require('cluster');
const http = require('http');
const crypto = require('crypto');

const PORT = parseInt(process.env.PORT || '8080', 10);
const WORKERS = parseInt(process.env.WORKERS || '2', 10);
const CLUSTER_NAME = process.env.CLUSTER_NAME || 'local';
const POD_NAME = process.env.POD_NAME || require('os').hostname();
const BASE_LATENCY_MS = parseInt(process.env.LATENCY_MS || '20', 10);
const JITTER_MS = parseInt(process.env.LATENCY_JITTER_MS || '10', 10);
const DEFAULT_PAYLOAD_KB = parseFloat(process.env.PAYLOAD_KB || '1');
const ERROR_RATE = parseFloat(process.env.ERROR_RATE || '0');
const KEEPALIVE_TIMEOUT_MS = parseInt(process.env.KEEPALIVE_TIMEOUT_MS || '65000', 10);

if (cluster.isPrimary && WORKERS > 1) {
  console.log(`mock-backend: primario ${process.pid} subindo ${WORKERS} workers (cluster=${CLUSTER_NAME})`);
  // O estado de caos precisa valer para o POD inteiro (o readinessProbe cai
  // em qualquer worker): o worker que recebe /chaos/* avisa o primario, que
  // repassa para todos -- inclusive workers recriados depois.
  let chaosState = null;
  const fork = () => {
    const w = cluster.fork();
    w.on('message', (msg) => {
      if (!msg || msg.type !== 'chaos') return;
      chaosState = msg.state;
      for (const id in cluster.workers) cluster.workers[id].send(msg);
    });
    if (chaosState) w.send({ type: 'chaos', state: chaosState });
  };
  for (let i = 0; i < WORKERS; i++) fork();
  cluster.on('exit', (w, code) => {
    console.log(`worker ${w.process.pid} saiu (code=${code}), recriando`);
    fork();
  });
  return;
}

const chaos = { failHealth: false, extraLatencyMs: 0, errorRate: ERROR_RATE };
process.on('message', (msg) => {
  if (msg && msg.type === 'chaos') Object.assign(chaos, msg.state);
});
function setChaos(patch) {
  Object.assign(chaos, patch);
  if (process.send) process.send({ type: 'chaos', state: Object.assign({}, chaos) });
}

const FILLER = 'x'.repeat(1024);
function filler(kb) {
  const n = Math.max(0, Math.floor(kb));
  return n > 0 ? FILLER.repeat(n) : '';
}

function send(res, status, body, extraHeaders) {
  const payload = JSON.stringify(body);
  res.writeHead(status, Object.assign({
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(payload),
  }, extraHeaders || {}));
  res.end(payload);
}

function latencyFor(q) {
  if (q.has('latency')) return Math.max(0, parseInt(q.get('latency'), 10) || 0);
  const jitter = JITTER_MS > 0 ? Math.floor(Math.random() * JITTER_MS) : 0;
  return BASE_LATENCY_MS + jitter + chaos.extraLatencyMs;
}

function readBody(req, limitBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > limitBytes) { reject(new Error('payload muito grande')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function traceEcho(req) {
  // Headers que o Kong injeta (correlation-id, opentelemetry, openid-connect
  // upstream headers). Ecoar no corpo facilita validar a cadeia de plugins
  // sem abrir o Dynatrace/collector.
  const h = req.headers;
  return {
    correlation_id: h['x-correlation-id'] || null,
    traceparent: h['traceparent'] || null,
    client_id: h['x-client-id'] || null,
    consumer: h['x-consumer-username'] || null,
    canal: h['x-canal'] || null,
  };
}

async function handle(req, res) {
  const url = new URL(req.url, 'http://localhost');
  const path = url.pathname;
  const q = url.searchParams;
  const common = { 'X-Backend-Cluster': CLUSTER_NAME, 'X-Backend-Pod': POD_NAME };

  // --- saude e caos (sem latencia artificial) -----------------------------
  if (path === '/health' || path === '/ready') {
    if (chaos.failHealth) return send(res, 503, { status: 'DOWN', cluster: CLUSTER_NAME, pod: POD_NAME }, common);
    return send(res, 200, { status: 'UP', cluster: CLUSTER_NAME, pod: POD_NAME }, common);
  }
  if (path === '/chaos/fail') { setChaos({ failHealth: true }); return send(res, 200, { chaos: 'health=503' }, common); }
  if (path === '/chaos/recover') {
    setChaos({ failHealth: false, extraLatencyMs: 0, errorRate: ERROR_RATE });
    return send(res, 200, { chaos: 'recuperado' }, common);
  }
  if (path === '/chaos/latency') {
    setChaos({ extraLatencyMs: Math.max(0, parseInt(q.get('ms') || '0', 10)) });
    return send(res, 200, { chaos: `latencia extra ${chaos.extraLatencyMs} ms` }, common);
  }
  if (path === '/chaos/errors') {
    setChaos({ errorRate: Math.min(1, Math.max(0, parseFloat(q.get('rate') || '0'))) });
    return send(res, 200, { chaos: `taxa de erro ${chaos.errorRate}` }, common);
  }

  // --- perf: rotas sem logica, para medir o overhead do proprio Kong ------
  if (path === '/perf/echo') {
    // Sem latencia nem payload: mede o teto do gateway (cenario "sem plugins"
    // vs "cadeia completa").
    return send(res, 200, { ok: true, cluster: CLUSTER_NAME }, common);
  }

  const delay = latencyFor(q);
  await new Promise((r) => setTimeout(r, delay));

  if (chaos.errorRate > 0 && Math.random() < chaos.errorRate) {
    return send(res, 500, { erro: 'falha simulada (chaos)', cluster: CLUSTER_NAME }, common);
  }

  if (path === '/perf/payload') {
    const kb = q.has('kb') ? parseFloat(q.get('kb')) : DEFAULT_PAYLOAD_KB;
    return send(res, 200, { kb, latency_ms: delay, data: filler(kb) }, common);
  }

  // --- APIs de negocio ficticias (contrato em openapi/) --------------------
  let m = path.match(/^\/contas\/([\w-]+)\/saldo$/);
  if (m && req.method === 'GET') {
    return send(res, 200, {
      conta: m[1], saldo: 15234.56, moeda: 'BRL', atualizado_em: new Date().toISOString(),
      latency_ms: delay, trace: traceEcho(req),
    }, common);
  }

  m = path.match(/^\/contas\/([\w-]+)\/extrato$/);
  if (m && req.method === 'GET') {
    const limit = Math.min(500, Math.max(1, parseInt(q.get('limit') || '20', 10)));
    const lancamentos = [];
    for (let i = 0; i < limit; i++) {
      lancamentos.push({ id: `LCT-${i + 1}`, valor: ((i % 7) - 3) * 37.5, descricao: `Lancamento ${i + 1}`, data: '2026-11-01' });
    }
    return send(res, 200, { conta: m[1], lancamentos, latency_ms: delay, trace: traceEcho(req) }, common);
  }

  if (path === '/pix/pagamentos' && req.method === 'POST') {
    let body;
    try {
      body = JSON.parse(await readBody(req, 1024 * 1024) || '{}');
    } catch (e) {
      return send(res, 400, { erro: 'JSON invalido' }, common);
    }
    // Validacao "de backend" propositalmente simples: a validacao de contrato
    // deve acontecer no Kong (plugin request-validator) -- se chegar lixo
    // aqui, o plugin nao esta aplicado.
    const e2e = 'E' + crypto.randomBytes(15).toString('hex').toUpperCase();
    return send(res, 201, {
      end_to_end_id: e2e, status: 'ACEITO', valor: body.valor, chave: body.chave_destino,
      latency_ms: delay, trace: traceEcho(req),
    }, common);
  }

  m = path.match(/^\/cotacoes\/([A-Za-z]{3})$/);
  if (m && req.method === 'GET') {
    return send(res, 200, {
      moeda: m[1].toUpperCase(), compra: 5.4321, venda: 5.4789, gerado_em: new Date().toISOString(),
      gerado_por: POD_NAME, latency_ms: delay,
    }, Object.assign({ 'Cache-Control': 'public, max-age=30' }, common));
  }

  return send(res, 404, { erro: 'rota nao encontrada', path }, common);
}

const server = http.createServer((req, res) => {
  handle(req, res).catch((err) => send(res, 500, { erro: String(err && err.message || err) }));
});
server.keepAliveTimeout = KEEPALIVE_TIMEOUT_MS;
server.headersTimeout = KEEPALIVE_TIMEOUT_MS + 1000;
server.listen(PORT, () => console.log(`mock-backend pid=${process.pid} ouvindo em ${PORT} (cluster=${CLUSTER_NAME}, latencia=${BASE_LATENCY_MS}+${JITTER_MS}ms)`));

process.on('SIGTERM', () => server.close(() => process.exit(0)));
