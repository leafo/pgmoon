
class PostgresHstore

getmetatable(PostgresHstore).__call = (t) =>
  setmetatable t, @__base

encode_hstore = do
  quote = (v) -> '"' .. (v .. '')\gsub('[\\"]', '\\%0') .. '"'

  (tbl, escape_literal) ->
    unless escape_literal
      import Postgres from require "pgmoon"
      default_escape_literal = (v) ->
        Postgres.escape_literal nil, v

      escape_literal = default_escape_literal

    buffer = {}
    null = require("pgmoon").Postgres.NULL
    for k, v in pairs(tbl)
      table.insert buffer, quote(k) .. "=>" .. (v == null and "NULL" or quote(v))

    escape_literal table.concat buffer, ", "

decode_hstore = do
  import P, R, S, V, Ct, C, Cs, Cc, Cg, Cf from require "lpeg"
  g = P {
    "hstore"

    hstore: Cf(Ct("") * (V"pair" * (V"delim" * V"pair")^0)^-1, rawset) * -1
    pair: Cg(V"value" * "=>" * (V"value" + V"null"))
    value: V"invalid_char" + V"string"

    string: P'"' * Cs(
      (P([[\\]]) / [[\]] + P([[\"]]) / [["]] + (P(1) - P'"'))^0
    ) * P'"'

    null: P"NULL" * Cc false

    invalid_char: S" \t\r\n" / -> error "got unexpected whitespace"

    delim: P", "
  }

  (str, convert_fn, pg) ->
    out = (assert g\match(str), "failed to parse postgresql hstore")
    null = (pg or require("pgmoon").Postgres).NULL

    for k, v in pairs out
      out[k] = null if v == false

    setmetatable out, PostgresHstore.__base

    out



{ :encode_hstore, :decode_hstore, :PostgresHstore }

