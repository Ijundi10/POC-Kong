-- bradesco-auth: os modelos de seguranca JWK e mTLS do Bradesco num plugin Lua.
--
-- E uma "reescrita" do plugin jwt nativo: reaproveita o parser dele
-- (kong.plugins.jwt.jwt_parser) e troca o resto pelo que o banco usa hoje no Axway:
--   * chave publica em JWK guardada no gateway (entidades key_sets/keys), achada
--     pelo iss do token (nome do key set = iss normalizado, ver key_set_name) e
--     pelo kid (rotacao de chave);
--   * escopos (scp) da API + do metodo/path, vindos da tag x-brad-scopes;
--   * claims extras com valores permitidos (ex.: org = organizacao da API);
--   * modo mTLS: certificado do cliente no header x-client-cert (TLS terminado no
--     Application Gateway), thumbprint comparado com cnf.x5t#S256 do token. A
--     validacao do certificado contra a CA e o consumer saem do header-cert-auth
--     (plugin nativo, prioridade 1009, roda antes deste).
--   * headers para o backend com sujeito, clientId e tipo de autenticacao.
-- O JWE e aberto antes pelo jwe-decrypt (nativo, prioridade 1999).

local jwt_decoder = require "kong.plugins.jwt.jwt_parser"
local pkey        = require "resty.openssl.pkey"
local x509        = require "resty.openssl.x509"
local lrucache    = require "resty.lrucache"

local kong          = kong
local ngx           = ngx
local type          = type
local pairs         = pairs
local ipairs        = ipairs
local tostring      = tostring
local fmt           = string.format
local concat        = table.concat
local sort          = table.sort
local encode_base64 = ngx.encode_base64
local decode_base64 = ngx.decode_base64
local re_match      = ngx.re.match

local BradescoAuth = {
  PRIORITY = 1004,   -- depois de jwe-decrypt (1999) e header-cert-auth (1009)
  VERSION  = "0.1.0",
}

-- PEM derivado do JWK, por chave e versao: converter JWK -> PEM custa CPU e a
-- leitura da entidade em si (LMDB no DB-less) e barata. A versao (updated_at)
-- garante que rotacao/troca de chave nunca usa material velho.
local pem_cache = assert(lrucache.new(1000))


local function b64url(raw)
  return (encode_base64(raw):gsub("%+", "-"):gsub("/", "_"):gsub("=", ""))
end


local function reject(status, error_code, msg, detail)
  -- Motivo detalhado so no log (troubleshooting); o cliente recebe a mensagem curta.
  kong.log.info("token rejeitado (", status, "): ", msg, detail and (" - " .. detail) or "")
  return kong.response.exit(status, { message = msg }, {
    ["WWW-Authenticate"] = fmt('Bearer error="%s", error_description="%s"', error_code, msg),
  })
end


local function bearer_token()
  local auth = kong.request.get_header("authorization")
  if not auth then
    return nil, "token ausente"
  end
  if type(auth) == "table" then
    return nil, "mais de um header Authorization"
  end
  local m = re_match(auth, [[^\s*Bearer\s+(\S+)\s*$]], "joi")
  if m then
    return m[1]
  end
  -- O jwe-decrypt devolve o token aberto sem o prefixo "Bearer".
  if re_match(auth, [[^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$]], "jo") then
    return auth
  end
  return nil, "header Authorization sem Bearer"
end


-- Nome do key set de um emissor. O Konnect so aceita [0-9a-zA-Z.-_~] no nome,
-- entao o iss vira: sem o esquema, e qualquer outro caractere trocado por "~".
--   https://idp-a.lab.bradesco        -> idp-a.lab.bradesco
--   https://sso.bradesco/oauth2/token -> sso.bradesco~oauth2~token
local function key_set_name(iss)
  return (iss:gsub("^https?://", ""):gsub("[^%w%.%-_~]", "~"))
end


-- Acha a chave publica do emissor: key set pelo iss, chave pelo kid.
-- Retorna pem | nil, motivo, erro_interno
local function public_key_for(iss, kid)
  local set, err = kong.db.key_sets:select_by_name(key_set_name(iss))
  if err then
    return nil, "erro ao ler key set", true
  end
  if not set then
    return nil, "emissor sem chave cadastrada"
  end

  local key
  if kid then
    key, err = kong.db.keys:select_by_cache_key(kong.db.keys:cache_key({ kid = kid, set = { id = set.id } }))
    if err then
      return nil, "erro ao ler chave", true
    end
  else
    -- Sem kid no token: so da para decidir se o emissor tiver uma unica chave.
    for row, e in kong.db.keys:each_for_set({ id = set.id }) do
      if e then
        return nil, "erro ao ler chave", true
      end
      if key then
        return nil, "token sem kid e emissor com mais de uma chave"
      end
      key = row
    end
  end
  if not key then
    return nil, "kid desconhecido para o emissor"
  end

  local ck = key.id .. ":" .. tostring(key.updated_at)
  local pem = pem_cache:get(ck)
  if pem then
    return pem
  end

  local pk, perr
  if key.jwk then
    pk, perr = pkey.new(key.jwk, { format = "JWK" })
  elseif key.pem and key.pem.public_key then
    pk, perr = pkey.new(key.pem.public_key, { format = "PEM" })
  end
  if not pk then
    kong.log.err("chave ", key.name or key.id, " invalida: ", perr)
    return nil, "chave do emissor invalida", true
  end
  pem = pk:tostring("public", "PEM")
  pem_cache:set(ck, pem)
  return pem
end


local function scope_set(value)
  local set, list = {}, {}
  if type(value) == "string" then
    for s in value:gmatch("%S+") do
      if not set[s] then set[s] = true; list[#list + 1] = s end
    end
  elseif type(value) == "table" then
    for _, s in ipairs(value) do
      if type(s) == "string" and not set[s] then set[s] = true; list[#list + 1] = s end
    end
  end
  sort(list)
  return set, list
end


local function scopes_ok(conf, have)
  local required = conf.scopes_required
  if not required or #required == 0 then
    return true
  end
  if conf.scopes_match == "any" then
    for _, s in ipairs(required) do
      if have[s] then return true end
    end
    return false, concat(required, " | ")
  end
  local missing = {}
  for _, s in ipairs(required) do
    if not have[s] then missing[#missing + 1] = s end
  end
  if #missing > 0 then
    return false, concat(missing, " ")
  end
  return true
end


local function claim_matches(value, allowed)
  local ok = {}
  for _, a in ipairs(allowed) do ok[a] = true end
  if type(value) == "table" then
    for _, v in ipairs(value) do
      if ok[tostring(v)] then return true end
    end
    return false
  end
  return value ~= nil and ok[tostring(value)] == true
end


-- Le o certificado do header (TLS terminado antes do Kong) e devolve o
-- thumbprint SHA-256 em base64url, no formato do cnf.x5t#S256.
local function header_cert_thumbprint(conf)
  local raw = kong.request.get_header(conf.certificate_header_name)
  if not raw or raw == "" then
    return nil, "certificado ausente"
  end
  if type(raw) == "table" then
    return nil, "mais de um header de certificado"
  end

  local data
  if conf.certificate_header_format == "url_encoded" then
    data = ngx.unescape_uri(raw)
  else
    data = decode_base64(raw)
    if not data then
      return nil, "certificado em base64 invalido"
    end
  end
  local typ = data:find("-----BEGIN", 1, true) and "PEM" or "DER"
  local crt = x509.new(data, typ)
  if not crt then
    return nil, "certificado invalido"
  end
  local digest, err = crt:digest("sha256")
  if not digest then
    return nil, "falha no thumbprint: " .. tostring(err)
  end
  return b64url(digest)
end


function BradescoAuth:access(conf)
  local token, terr = bearer_token()
  if not token then
    return reject(401, "invalid_token", terr)
  end

  local jwt, perr = jwt_decoder:new(token)
  if not jwt then
    return reject(401, "invalid_token", "token mal formado", perr)
  end
  local header, claims = jwt.header, jwt.claims

  -- 1. Algoritmo da lista fechada
  local alg_ok = false
  for _, a in ipairs(conf.algorithms) do
    if header.alg == a then alg_ok = true; break end
  end
  if not alg_ok then
    return reject(401, "invalid_token", "algoritmo nao permitido", tostring(header.alg))
  end

  -- 2. Emissor
  local iss = claims.iss
  if type(iss) ~= "string" or iss == "" then
    return reject(401, "invalid_token", "token sem iss")
  end
  if conf.issuers_allowed and #conf.issuers_allowed > 0 and not claim_matches(iss, conf.issuers_allowed) then
    return reject(401, "invalid_token", "emissor nao aceito", iss)
  end

  -- 3. Chave (JWK no gateway, pelo iss + kid) e assinatura
  local pem, kerr, internal = public_key_for(iss, header.kid)
  if not pem then
    if internal then
      return kong.response.exit(500, { message = "erro interno na validacao do token" })
    end
    return reject(401, "invalid_token", "assinatura invalida", kerr .. " (iss=" .. iss .. ", kid=" .. tostring(header.kid) .. ")")
  end
  local ran, valid = pcall(jwt.verify_signature, jwt, pem)
  if not ran or not valid then
    return reject(401, "invalid_token", "assinatura invalida", "iss=" .. iss .. ", kid=" .. tostring(header.kid))
  end

  -- 4. Validade temporal (exp obrigatorio, nbf e iat com tolerancia)
  local now, skew = ngx.time(), conf.clock_skew
  if type(claims.exp) ~= "number" then
    return reject(401, "invalid_token", "token sem exp")
  end
  if claims.exp + skew <= now then
    return reject(401, "invalid_token", "token expirado")
  end
  if type(claims.nbf) == "number" and claims.nbf - skew > now then
    return reject(401, "invalid_token", "token ainda nao valido (nbf)")
  end
  if type(claims.iat) == "number" then
    if claims.iat - skew > now then
      return reject(401, "invalid_token", "token emitido no futuro (iat)")
    end
    if conf.max_token_age > 0 and now - claims.iat > conf.max_token_age then
      return reject(401, "invalid_token", "token antigo demais (iat)")
    end
  end

  -- 5. mTLS: token vinculado ao certificado apresentado
  if conf.mtls_binding == "strict" then
    local cnf = type(claims.cnf) == "table" and claims.cnf or {}
    local expected = cnf["x5t#S256"] or cnf["x5t#256"]
    if type(expected) ~= "string" then
      return reject(401, "invalid_token", "token sem cnf.x5t#S256")
    end
    local thumb, cerr = header_cert_thumbprint(conf)
    if not thumb then
      return reject(401, "invalid_token", cerr)
    end
    if thumb ~= expected then
      return reject(401, "invalid_token", "token nao pertence ao certificado apresentado")
    end
  end

  -- 6. Escopos
  local have, scope_list = scope_set(claims[conf.scopes_claim])
  local sok, missing = scopes_ok(conf, have)
  if not sok then
    return reject(403, "insufficient_scope", "escopo insuficiente", missing)
  end

  -- 7. Claims extras (ex.: organizacao da API)
  if conf.claims_required then
    for name, allowed in pairs(conf.claims_required) do
      if not claim_matches(claims[name], allowed) then
        return reject(403, "insufficient_scope", "claim " .. name .. " nao autorizada", tostring(claims[name]))
      end
    end
  end

  -- 8. Consumer (clientId)
  local consumer = kong.client.get_consumer()
  if consumer then
    -- mTLS: o consumer veio do certificado; o token tem que ser do mesmo cliente
    local claim = conf.consumer_match_claim
    if claim then
      local v = claims[claim]
      if v == nil or (tostring(v) ~= consumer.username and tostring(v) ~= consumer.custom_id) then
        return reject(403, "insufficient_scope", "token de outro cliente", claim .. "=" .. tostring(v))
      end
    end
  elseif conf.consumer_claim then
    local v = claims[conf.consumer_claim]
    if type(v) ~= "string" then
      return reject(401, "invalid_token", "token sem " .. conf.consumer_claim)
    end
    local c, cerr = kong.client.load_consumer(v, true)
    if cerr then
      kong.log.err("erro ao carregar consumer: ", cerr)
      return kong.response.exit(500, { message = "erro interno na validacao do token" })
    end
    if not c then
      return reject(401, "invalid_token", "cliente nao cadastrado", v)
    end
    kong.client.authenticate(c, nil)
    consumer = c
    -- authenticate() nao cria os X-Consumer-*; os plugins nativos (jwt, key-auth)
    -- criam. Mesmo contrato com o backend nos dois modelos.
    local set_header, clear_header = kong.service.request.set_header, kong.service.request.clear_header
    set_header("X-Consumer-ID", c.id)
    if c.username then set_header("X-Consumer-Username", c.username) else clear_header("X-Consumer-Username") end
    if c.custom_id then set_header("X-Consumer-Custom-ID", c.custom_id) else clear_header("X-Consumer-Custom-ID") end
    clear_header("X-Anonymous-Consumer")
  end

  -- 9. Contexto para os proximos plugins e headers para o backend
  local tipo = conf.mtls_binding == "strict" and "mTLS" or "JWK"
  kong.ctx.shared.authenticated_jwt_token = token
  kong.ctx.shared.bradesco_auth = { iss = iss, sub = claims.sub, scopes = scope_list, tipo = tipo }

  if conf.upstream_headers then
    local set_header = kong.service.request.set_header
    set_header("X-Authenticated-Subject", tostring(claims.sub or ""))
    set_header("X-Client-Id", consumer and (consumer.custom_id or consumer.username) or tostring(claims.sub or ""))
    set_header("X-Tipo-Autenticacao", tipo)
    set_header("X-Authenticated-Scope", concat(scope_list, " "))
    set_header("X-Token-Issuer", iss)
  end
end


return BradescoAuth
