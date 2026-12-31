#include <lua.h>
#include <lauxlib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if LUA_VERSION_NUM >= 502
#undef lua_objlen
#define lua_objlen lua_rawlen
#endif

enum { KIND_STRING, KIND_NUMBER, KIND_BOOLEAN, KIND_CUSTOM };

/* MaxTupleAttributeNumber in postgres, larger results use the Lua parser */
#define MAX_FIELDS 1664

/* object id, attribute number, type oid, type size, type modifier, format */
#define FIELD_DESC_SIZE 18

/* longer decimal numbers are converted by Lua */
#define MAX_DECIMAL_LEN 63

/* parse_result arguments and the custom column list */
enum { ARG_ROW_DESC = 1, ARG_ROWS, ARG_PG_TYPES, ARG_NULL, ARG_ARRAY_MODE,
  IDX_CUSTOM, IDX_NAMES };

#define IS_NAME(str, len, name) \
  ((len) == sizeof(name) - 1 && memcmp((str), (name), sizeof(name) - 1) == 0)

static uint32_t read_uint4(const unsigned char *p) {
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static int read_uint2(const unsigned char *p) {
  return p[0] << 8 | p[1];
}

/* must give the same result as tonumber in every Lua version */
static void push_number(lua_State *L, const char *str, size_t len) {
  size_t i = 0;
  int negative = 0;
  int64_t value = 0;
  int top = lua_gettop(L);

  if (len > 0 && str[0] == '-') {
    negative = 1;
    i = 1;
  }

  /* 15 digits always fit exactly in a double */
  if (len > i && len - i <= 15) {
    for (; i < len; i++) {
      unsigned digit = (unsigned char)str[i] - '0';
      if (digit > 9) break;
      value = value * 10 + digit;
    }

    /* -0 is left to the general case, it's a distinct double */
    if (i == len && !(negative && value == 0)) {
      if (negative) value = -value;
#if LUA_VERSION_NUM >= 503
      /* lua_Integer can be 32 bits */
      if ((lua_Integer)value == value) {
        lua_pushinteger(L, (lua_Integer)value);
        return;
      }
#else
      lua_pushnumber(L, (lua_Number)value);
      return;
#endif
    }
  }

  /*
   * Decimal text is converted with strtod, which avoids creating a Lua string
   * for it. Anything strtod doesn't consume entirely is left to Lua, including
   * when the locale has a different decimal point. So are exponents of more
   * than 3 digits, which LuaJIT can reject.
   */
  if (len > 0 && len <= MAX_DECIMAL_LEN && sizeof(lua_Number) == sizeof(double)) {
    int decimal = 1;
    int has_fraction = 0;
    size_t exponent_start = len;

    for (i = 0; i < len; i++) {
      char c = str[i];
      if (c == 'e' || c == 'E') {
        has_fraction = 1;
        exponent_start = i;
      } else if (c == '.') {
        has_fraction = 1;
      } else if (!((c >= '0' && c <= '9') || c == '-' || c == '+')) {
        decimal = 0;
        break;
      }
    }

    /* the exponent's length includes the e and a sign */
    if (len - exponent_start > 5) decimal = 0;

#if LUA_VERSION_NUM >= 503
    /* text without a fraction or exponent can be an integer */
    if (!has_fraction) decimal = 0;
#else
    (void)has_fraction;
#endif

    if (decimal) {
      char buffer[MAX_DECIMAL_LEN + 1];
      char *number_end;

      memcpy(buffer, str, len);
      buffer[len] = 0;

      double number = strtod(buffer, &number_end);
      if (number_end == buffer + len) {
        lua_pushnumber(L, (lua_Number)number);
        return;
      }
    }
  }

  lua_pushlstring(L, str, len);

#if LUA_VERSION_NUM >= 503
  if (lua_stringtonumber(L, lua_tostring(L, -1)) == len + 1) {
    lua_remove(L, -2);
    return;
  }
  /* a number is also pushed when only the text before an embedded NUL parses */
  lua_settop(L, top);
  lua_pushnil(L);
#else
  if (lua_isnumber(L, -1)) {
    lua_Number number = lua_tonumber(L, -1);
    lua_settop(L, top);
    lua_pushnumber(L, number);
  } else {
    lua_settop(L, top);
    lua_pushnil(L);
  }
#endif
}

/*
 * parse_result(row_desc, rows, pg_types, null, array_mode)
 *
 * Replaces each data row message in rows with a table of its values. A nil
 * null leaves NULL columns out of the row.
 *
 * Deserializers are never called from here since they could yield or be
 * replaced by the user. Columns that need one are left as strings and returned
 * as a flat list of {key, type_name, ...}, or nil if there are none.
 *
 * Returns false with rows untouched when the Lua parser must be used: there are
 * more than MAX_FIELDS columns, or a column in that list shares its name with
 * another column.
 *
 * In array mode the second return value is the list of field names.
 */
static int parse_result(lua_State *L) {
  size_t desc_len;
  const unsigned char *desc = (const unsigned char *)luaL_checklstring(L, ARG_ROW_DESC, &desc_len);
  luaL_checktype(L, ARG_ROWS, LUA_TTABLE);
  luaL_checktype(L, ARG_PG_TYPES, LUA_TTABLE);
  lua_settop(L, ARG_ARRAY_MODE);

  int has_null = !lua_isnil(L, ARG_NULL);
  int array_mode = lua_toboolean(L, ARG_ARRAY_MODE);

  unsigned char kinds[MAX_FIELDS];
  int num_custom = 0;
  int i, j, r;

  if (desc_len < 2) {
    return luaL_error(L, "pgmoon: truncated row description");
  }

  int num_fields = read_uint2(desc);
  if (num_fields > MAX_FIELDS) {
    lua_pushboolean(L, 0);
    return 1;
  }

  luaL_checkstack(L, num_fields + 10, "pgmoon: too many fields");
  lua_pushnil(L); /* IDX_CUSTOM */

  size_t offset = 2;
  for (i = 0; i < num_fields; i++) {
    const unsigned char *name = desc + offset;
    const unsigned char *name_end = memchr(name, 0, desc_len - offset);

    if (!name_end || (size_t)(desc + desc_len - name_end) < 1 + FIELD_DESC_SIZE) {
      return luaL_error(L, "pgmoon: truncated row description");
    }

    lua_pushlstring(L, (const char *)name, name_end - name); /* IDX_NAMES + i */

    const unsigned char *field = name_end + 1;
    offset = field + FIELD_DESC_SIZE - desc;

    if (read_uint2(field + 16) != 0) {
      return luaL_error(L, "don't know how to handle format");
    }

#if LUA_VERSION_NUM >= 503
    /* lua_Number can be a 32 bit float, which can't hold every oid */
    lua_pushinteger(L, (lua_Integer)read_uint4(field + 6));
#else
    lua_pushnumber(L, read_uint4(field + 6));
#endif
    lua_gettable(L, ARG_PG_TYPES);

    kinds[i] = KIND_CUSTOM;
    if (!lua_toboolean(L, -1)) {
      kinds[i] = KIND_STRING;
    } else if (lua_type(L, -1) == LUA_TSTRING) {
      size_t type_len;
      const char *type_name = lua_tolstring(L, -1, &type_len);
      if (IS_NAME(type_name, type_len, "string")) {
        kinds[i] = KIND_STRING;
      } else if (IS_NAME(type_name, type_len, "number")) {
        kinds[i] = KIND_NUMBER;
      } else if (IS_NAME(type_name, type_len, "boolean")) {
        kinds[i] = KIND_BOOLEAN;
      }
    }

    if (kinds[i] == KIND_CUSTOM) {
      if (num_custom == 0) {
        lua_newtable(L);
        lua_replace(L, IDX_CUSTOM);
      }

      if (array_mode) {
        lua_pushinteger(L, i + 1);
      } else {
        lua_pushvalue(L, IDX_NAMES + i);
      }
      lua_rawseti(L, IDX_CUSTOM, ++num_custom);
      lua_pushvalue(L, -1);
      lua_rawseti(L, IDX_CUSTOM, ++num_custom);
    }

    lua_pop(L, 1);
  }

  if (num_custom > 0 && !array_mode) {
    for (i = 0; i < num_fields; i++) {
      if (kinds[i] != KIND_CUSTOM) continue;
      for (j = 0; j < num_fields; j++) {
        if (j != i && lua_rawequal(L, IDX_NAMES + i, IDX_NAMES + j)) {
          lua_pushboolean(L, 0);
          return 1;
        }
      }
    }
  }

  int num_rows = (int)lua_objlen(L, ARG_ROWS);
  for (r = 1; r <= num_rows; r++) {
    lua_rawgeti(L, ARG_ROWS, r);

    size_t row_len;
    const unsigned char *pos = (const unsigned char *)lua_tolstring(L, -1, &row_len);
    if (!pos || row_len < 2) {
      return luaL_error(L, "pgmoon: truncated data row");
    }

    const unsigned char *end = pos + row_len;
    int num_values = read_uint2(pos);
    pos += 2;

    if (num_values > num_fields) {
      return luaL_error(L, "pgmoon: data row has more values than the row description");
    }

    if (array_mode) {
      lua_createtable(L, num_values, 0);
    } else {
      lua_createtable(L, 0, num_values);
    }

    for (i = 0; i < num_values; i++) {
      if (end - pos < 4) {
        return luaL_error(L, "pgmoon: truncated data row");
      }

      uint32_t len = read_uint4(pos);
      pos += 4;

      int is_null = len >= 0x80000000u;
      if (is_null && !has_null) continue;

      if (!is_null && (size_t)(end - pos) < len) {
        return luaL_error(L, "pgmoon: truncated data row");
      }

      if (!array_mode) {
        lua_pushvalue(L, IDX_NAMES + i);
      }

      if (is_null) {
        lua_pushvalue(L, ARG_NULL);
      } else {
        switch (kinds[i]) {
          case KIND_NUMBER:
            push_number(L, (const char *)pos, len);
            break;
          case KIND_BOOLEAN:
            lua_pushboolean(L, len == 1 && *pos == 't');
            break;
          default:
            lua_pushlstring(L, (const char *)pos, len);
        }
        pos += len;
      }

      if (array_mode) {
        lua_rawseti(L, -2, i + 1);
      } else {
        lua_rawset(L, -3);
      }
    }

    lua_rawseti(L, ARG_ROWS, r);
    lua_pop(L, 1);
  }

  lua_pushvalue(L, IDX_CUSTOM);
  if (!array_mode) return 1;

  lua_createtable(L, num_fields, 0);
  for (i = 0; i < num_fields; i++) {
    lua_pushvalue(L, IDX_NAMES + i);
    lua_rawseti(L, -2, i + 1);
  }
  return 2;
}

int luaopen_pgmoon_parser(lua_State *L) {
  lua_newtable(L);
  lua_pushcfunction(L, parse_result);
  lua_setfield(L, -2, "parse_result");
  return 1;
}
