import Postgres from require "pgmoon"

has_parser, parser = pcall require, "pgmoon.parser"

BOOL, BYTEA, INT8, TEXT, INT4, JSON, FLOAT8, INT4_ARRAY, NUMERIC = 16, 17, 20, 25, 23, 114, 701, 1007, 1700

describe "pgmoon.parser", ->
  unless has_parser and parser
    it "(disabled)", -> pending "pgmoon.parser is not compiled"
    return

  local encoder

  setup ->
    encoder = Postgres!

  row_desc = (fields) ->
    out = { encoder\encode_int #fields, 2 }
    for {name, oid} in *fields
      table.insert out, table.concat {
        name, "\0"
        encoder\encode_int 0
        encoder\encode_int 0, 2
        encoder\encode_int oid
        encoder\encode_int 0, 2
        encoder\encode_int 0
        encoder\encode_int 0, 2
      }
    table.concat out

  -- false is a NULL
  data_row = (values) ->
    out = { encoder\encode_int #values, 2 }
    for v in *values
      if v
        table.insert out, encoder\encode_int #v
        table.insert out, v
      else
        table.insert out, encoder\encode_int -1
    table.concat out

  use_lua = (pg) ->
    pg.use_c_parser = false
    pg

  parse = (pg, fields, rows, array_mode) ->
    pg._array_mode = array_mode
    pg\format_query_result row_desc(fields), [data_row row for row in *rows], "SELECT #{#rows}\0"

  -- nan is not equal to itself, and -0 is equal to 0
  describe_value = (v) ->
    switch type v
      when "table"
        {k, describe_value val for k, val in pairs v}
      when "number"
        "#{math.type and math.type(v) or "number"} #{string.format "%.17g", v}"
      else
        v

  assert_same_as_lua = (fields, rows, configure) ->
    for convert_null in *{false, true}
      for array_mode in *{false, true}
        results = for pg in *{Postgres(:convert_null), use_lua Postgres :convert_null}
          configure pg if configure
          describe_value parse pg, fields, rows, array_mode
        assert.same results[2], results[1]

  it "is used unless use_c_parser is false", ->
    s = spy.on parser, "parse_result"
    parse Postgres!, {{"a", INT4}}, {{"1"}}
    assert.spy(s).was.called 1
    parse use_lua(Postgres!), {{"a", INT4}}, {{"1"}}
    assert.spy(s).was.called 1
    parser.parse_result\revert!

  it "parses numbers", ->
    values = {
      "0", "-0", "1", "-1", "007", "-007", "123456789012345", "-123456789012345"
      "999999999999999", "1234567890123456", "9007199254740993"
      "9223372036854775807", "-9223372036854775808", "9223372036854775808"
      "123456789012345678901234567890", "1.5", "-1.5", "0.1", "1e+20", "1.5e-07"
      "NaN", "Infinity", "-Infinity", "", "-", "12a"
      "3000000000", "-3000000000", "1\0x", "1\0", "\0", "1.5\0x", " 1 ", "0x10"
      "0.0", "-0.0", "1.", ".5", "-.5", "+5", "+1.5", "1e5", "1E5", "-1e-5", "1e"
      "1e+", "1.5.5", "1-1", "--1", "e5", ".", "1e999", "-1e999", "1e-999"
      "0.40000000000000000000", "0.1428571428571429", "123456789.123456789"
      "0.30000000000000004", "2.2250738585072014e-308", "1.7976931348623157e308"
      "9007199254740993.0", "1." .. "0"\rep(61), "1." .. "0"\rep(62)
      "1" .. "0"\rep(70) .. ".5", "1e24963092", "0e8296750377818", "1e-0001"
    }
    for oid in *{INT8, INT4, FLOAT8, NUMERIC}
      assert_same_as_lua {{"a", oid}}, [{v} for v in *values]

    assert.same {{a: 5, b: -12.25}}, parse Postgres!, {{"a", INT4}, {"b", NUMERIC}}, {{"5", "-12.25"}}

  it "parses strings and booleans", ->
    assert_same_as_lua {{"a", TEXT}, {"b", BOOL}, {"c", 99999}}, {
      {"hello", "t", "unknown type"}
      {"", "f", ""}
      {false, false, false}
      {"line\nbreak \195\169", "t", string.rep "x", 100000}
    }

  it "parses no rows and no columns", ->
    assert_same_as_lua {{"a", TEXT}, {"b", JSON}}, {}
    assert_same_as_lua {}, {{}, {}}

  it "runs deserializers", ->
    assert_same_as_lua {{"id", INT4}, {"data", JSON}, {"nums", INT4_ARRAY}, {"raw", BYTEA}}, {
      {"1", '{"a":[1,2,"x"]}', "{1,2,3}", "\\x68656c6c6f"}
      {"2", false, "{}", false}
      {"3", '"plain string"', false, "\\x"}
    }

  it "runs custom deserializers", ->
    configure = (pg) ->
      pg\set_type_deserializer INT8, "bignumber", (val, name) => "#{name}:#{val}"
      pg\set_type_deserializer TEXT, "missing"
      pg\set_type_deserializer BOOL, "string"
      pg\set_type_deserializer 9999, 42, (val, name) => "#{name}:#{val}"
      pg\set_type_deserializer 9998, false

    fields = {{"a", INT8}, {"b", TEXT}, {"c", BOOL}, {"d", 9999}, {"e", 9998}}
    assert_same_as_lua fields, {{"5", "hi", "t", "x", "y"}, {false, false, false, false, false}}, configure

  it "matches types with large oids", ->
    configure = (pg) ->
      for oid in *{16777216, 16777217, 16777219}
        pg\set_type_deserializer oid, "type_#{oid}", (val, name) => "#{name}:#{val}"

    assert_same_as_lua {{"a", 16777217}, {"b", 16777218}, {"c", 16777219}}, {{"1", "2", "3"}}, configure

  it "handles duplicate names", ->
    assert_same_as_lua {{"a", INT4}, {"a", TEXT}, {"b", BOOL}}, {{"1", "two", "t"}, {"1", false, "f"}}
    assert_same_as_lua {{"a", JSON}, {"a", JSON}}, {{'"{}"', '"[]"'}, {'"{}"', false}}
    assert_same_as_lua {{"a", JSON}, {"a", TEXT}}, {{'{}', '[]'}, {false, '[]'}, {'{}', false}}

  it "supports replacing NULL", ->
    for null in *{0, {"custom"}}
      assert_same_as_lua {{"a", TEXT}, {"b", JSON}}, {{false, false}, {"null", '"null"'}}, (pg) -> pg.NULL = null

  it "parses many columns", ->
    for count in *{1664, 1665, 3000}
      assert_same_as_lua [{"col_#{i}", INT4} for i=1,count], {["#{i}" for i=1,count]}

  it "fails on truncated messages", ->
    types = Postgres.PG_TYPES
    desc = row_desc {{"id", INT4}, {"name", TEXT}}
    row = data_row {"12", "hello"}

    for len=0,#desc - 1
      assert.has_error -> parser.parse_result desc\sub(1, len), {row}, types

    for len=0,#row - 1
      assert.has_error -> parser.parse_result desc, {row\sub 1, len}, types

    assert.has_error -> parser.parse_result desc, {data_row {"1", "2", "3"}}, types
    assert.has_error -> parser.parse_result desc, {false}, types
    assert.has_error -> parser.parse_result "\0\1", {}, types
