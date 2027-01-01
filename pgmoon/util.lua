local flatten
do
  local __flatten
  __flatten = function(t, buffer)
    local _exp_0 = type(t)
    if "string" == _exp_0 then
      buffer[#buffer + 1] = t
    elseif "number" == _exp_0 then
      buffer[#buffer + 1] = tostring(t)
    elseif "table" == _exp_0 then
      for _index_0 = 1, #t do
        local thing = t[_index_0]
        __flatten(thing, buffer)
      end
    end
  end
  flatten = function(t)
    local buffer = { }
    __flatten(t, buffer)
    return table.concat(buffer)
  end
end
local encode_number
encode_number = function(v)
  local str = tostring(v)
  if v % 1 == 0 and tonumber(str) ~= v then
    return string.format("%.0f", v)
  else
    return str
  end
end
local encode_base64, decode_base64
if ngx then
  do
    local _obj_0 = ngx
    encode_base64, decode_base64 = _obj_0.encode_base64, _obj_0.decode_base64
  end
else
  encode_base64 = function(...)
    return (require("mime").b64(...))
  end
  decode_base64 = function(...)
    return (require("mime").unb64(...))
  end
end
return {
  flatten = flatten,
  encode_number = encode_number,
  encode_base64 = encode_base64,
  decode_base64 = decode_base64
}
