-- Schema do plugin bradesco-auth (ver handler.lua e docs/SEGURANCA-JWK-MTLS.md).
-- No Konnect este arquivo e enviado em /core-entities/plugin-schemas; o codigo
-- (handler.lua + schema.lua) vai para cada Data Plane.
local typedefs = require "kong.db.schema.typedefs"

local string_array = { type = "array", elements = { type = "string" }, default = {} }

return {
  name = "bradesco-auth",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- Emissores aceitos. Vazio = qualquer emissor que tenha key set cadastrado
          -- (o nome do key set e o proprio iss).
          { issuers_allowed = string_array },
          -- Lista fechada de algoritmos: impede alg=none e a confusao RS256 -> HS256.
          { algorithms = { type = "array", required = true,
              elements = { type = "string", one_of = {
                "RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "ES256", "ES384", "ES512" } },
              default = { "RS256", "PS256", "ES256" } } },
          { clock_skew = { type = "integer", default = 30, between = { 0, 300 } } },
          -- Idade maxima do token pelo iat, em segundos (0 = sem limite).
          { max_token_age = { type = "integer", default = 0, between = { 0, 86400 } } },

          -- Escopos: os da API somados aos do metodo/path (x-brad-scopes).
          { scopes_claim = { type = "string", default = "scp" } },
          { scopes_required = string_array },
          { scopes_match = { type = "string", default = "all", one_of = { "all", "any" } } },

          -- Claims extras com valores permitidos. Ex.: { org = { "bradesco-openapi" } }
          { claims_required = { type = "map", required = false,
              keys = { type = "string" },
              values = { type = "array", elements = { type = "string" } } } },

          -- Modo JWK: claim que identifica o consumer (pelo username).
          { consumer_claim = { type = "string", required = false } },
          -- Modo mTLS: o consumer vem do certificado (header-cert-auth); esta claim
          -- precisa bater com o username ou o custom_id dele.
          { consumer_match_claim = { type = "string", required = false } },

          -- Token vinculado ao certificado (RFC 8705, cnf.x5t#S256).
          { mtls_binding = { type = "string", default = "off", one_of = { "off", "strict" } } },
          { certificate_header_name = { type = "string", default = "x-client-cert" } },
          { certificate_header_format = { type = "string", default = "base64_encoded",
              one_of = { "base64_encoded", "url_encoded" } } },

          -- Headers para o backend: X-Authenticated-Subject, X-Client-Id,
          -- X-Tipo-Autenticacao, X-Authenticated-Scope, X-Token-Issuer.
          { upstream_headers = { type = "boolean", default = true } },
        },
      },
    },
  },
}
