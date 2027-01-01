
-- flattens arguments following the logic of ngx.socket's send method so that other sockets can emulate it
flatten = do
  __flatten = (t, buffer) ->
    switch type(t)
      when "string"
        buffer[#buffer + 1] = t
      when "number"
        buffer[#buffer + 1] = tostring t
      when "table"
        for thing in *t
          __flatten thing, buffer

  (t) ->
    buffer = {}
    __flatten t, buffer
    table.concat buffer

-- before Lua 5.5 tostring only keeps 14 significant digits, fractions are left
-- rounded so that float error isn't sent, eg. 0.1 + 0.2 -> 0.3
encode_number = (v) ->
  str = tostring v
  if v % 1 == 0 and tonumber(str) != v
    string.format "%.0f", v
  else
    str

local encode_base64, decode_base64

if ngx
  {:encode_base64, :decode_base64} = ngx
else
  -- mime is provided by luasocket, only needed for authentication
  encode_base64 = (...) -> (require("mime").b64 ...)
  decode_base64 = (...) -> (require("mime").unb64 ...)

{:flatten, :encode_number, :encode_base64, :decode_base64}
