import std/[xmlparser, unittest, xmltree, json, os, osproc, sequtils, strutils]

import kdl
import kdl/[jik, xik, prefs]

let testsDir = currentSourcePath().parentDir() / "test_cases"

suite "spec":
  for kind, path in walkDir(testsDir / "input"):
    if kind != pcFile:
      continue
    let filename = path.splitPath.tail
    let expectedPath = testsDir / "expected_kdl" / filename

    if fileExists(expectedPath):
      test "Valid: " & filename:
        check readFile(expectedPath) == parseKdlFile(path).pretty()
    else:
      test "Invalid: " & filename:
        expect(KdlError):
          discard parseKdlFile(path)

suite "examples":
  for kind, path in walkDir(testsDir / "examples"):
    if kind != pcFile:
      continue

    let filename = path.splitPath.tail

    test "Example: " & filename:
      discard parseKdlFile(path)

suite "XiK":
  for kind, path in walkDir(testsDir / "xik"):
    if kind != pcFile:
      continue

    let filename = path.splitPath.tail

    test "File: " & filename:
      let data = loadXml(path)
      # Here we compare strings otherwise it fails and I can't see why (maybe because they're refs)
      check $data == $data.toKdl(addComments = true).toXml(addComments = true)

suite "JiK":
  for kind, path in walkDir(testsDir / "jik"):
    if kind != pcFile:
      continue

    let filename = path.splitPath.tail

    test "File: " & filename:
      let data = parseFile(path)
      check data == data.toKdl().toJson()

suite "Other":
  test "Nodes":
    check toKdlArgs("abc", 123, 3.14, true, nil) ==
      ["abc".initKVal, 123.initKVal, 3.14.initKVal, true.initKVal, initKNull()]
    check toKdlProps({"a": "abc", "b": 123, "c": 3.14, "d": false, "e": nil}) == {
      "a": "abc".initKVal,
      "b": 123.initKVal,
      "c": 3.14.initKVal,
      "d": false.initKVal,
      "e": initKNull(),
    }.toTable

  test "Escaping":
    check ($toKdlVal("'")).parseKdl[0] == initKNode("'")

suite "Regressions":
  test "Integers beyond int64 become BigInt instead of crashing":
    check parseKdl("n 9223372036854775807")[0].args[0].kind == KInt64
    check parseKdl("n -9223372036854775808")[0].args[0].kind == KInt64
    for big in ["9223372036854775808", "-9223372036854775809",
                "18446744073709551615", "99999999999999999999999"]:
      let val = parseKdl("n " & big)[0].args[0]
      check val.kind == KBigInt
      check val.pretty() == big

  test "Hex, octal and binary that fit are plain integers":
    check parseKdl("n 0xff")[0].args[0].kInt == 255
    check parseKdl("n 0o17")[0].args[0].kInt == 15
    check parseKdl("n 0b101")[0].args[0].kInt == 5
    check parseKdl("n 0xffffffffffffffffff")[0].args[0].kind == KBigInt

  test "Signed hex, octal and binary":
    check parseKdl("n -0x10")[0].args[0].kInt == -16
    check parseKdl("n +0o17")[0].args[0].kInt == 15
    check parseKdl("n -0b11")[0].args[0].kInt == -3

  test "Decoding hex values and enums from integers":
    type
      Color = enum red, green
      C = object
        n: int
        c: Color
    check parseKdl("n 0x10; c 1").decodeKdl(C) == C(n: 16, c: green)

  test "Built values equal parsed values":
    check initKVal(1) == parseKdl("n 1")[0].args[0]
    check initKVal(1.5) == parseKdl("n 1.5")[0].args[0]
    check initKVal(1'u8) == initKVal(1'i64)
    check initKVal(-1) != initKVal(high(uint64))
    let node = toKdlNode:
      numbers(1, 2.5)
    check node == parseKdl("numbers 1 2.5")[0]

  test "Names that need quoting round-trip through pretty":
    for name in ["a\"b", "back\\slash", "true", "false", "null", "a\x01b",
                 "x\u200Ey", "+.5", "has space", ""]:
      let doc = @[initKNode(name, args = [initKVal(name)],
                            props = {name: initKVal(name)}.toTable)]
      let reparsed = parseKdl(doc.pretty())
      check reparsed[0].name == name
      check reparsed[0].args[0].kString == name
      check reparsed[0][name].kString == name

  test "Escaped disallowed code points are allowed in strings":
    check parseKdl("n \"a\\u{0001}b\"")[0].args[0].kString == "a\x01b"
    check parseKdl("n \"\\u{200e}\"")[0].args[0].kString == "\u200E"

  test "setTo converts numbers to the value's kind":
    var val = initKVal(1)
    val.setTo(3.9)
    check val.kInt == 3
    val = initKVal(1.5)
    val.setTo(2)
    check val.kFloat == 2.0

  test "Option fields decode and encode (Nim 2.0)":
    type Pkg = object
      name: string
      license: Option[string]
      authors: Option[seq[string]]
      missing: Option[int]
    let pkg = parseKdl("name kdl; license MIT; authors a b").decodeKdl(Pkg)
    check pkg == Pkg(name: "kdl", license: some("MIT"), authors: some(@["a", "b"]))
    check encodeKdlDoc(pkg).decodeKdl(Pkg) == pkg

  test "Narrowing raises KdlError, not a defect":
    let big = parseKdl("n 300")[0].args[0]
    expect(KdlError): discard big.kInt8
    expect(KdlError): discard big.get(uint8)
    expect(KdlError): discard initKVal(-1).kUInt8
    expect(KdlError): discard parseKdl("n 1e300")[0].args[0].get(int)
    expect(KdlError): discard initKVal(11).get(range[0 .. 10])
    var small = initKInt8(1)
    expect(KdlError): small.setInt(300)
    check parseKdl("n -128")[0].args[0].kInt8 == -128
    check initKVal(255).get(uint8) == 255
    check initKVal(3.9).get(int) == 3
    check initKVal(-3.9).get(int) == -3
    check initKVal(high(uint64)).kUInt64 == high(uint64)
    check initKVal(low(int64)).kInt64 == low(int64)

  test "Accessor errors name the kinds":
    try:
      discard initKVal(5).kString
      fail()
    except KdlError as e:
      check e.msg == "expected a string, got an integer"

  test "inline prints one line of KDL":
    let doc = parseKdl("(t)a 1 k=#true; b { c 2; d { e \"x y\" } }")
    check inline(doc) == "(t)a 1 k=#true; b { c 2; d { e \"x y\" } }"
    check parseKdl(inline(doc)) == doc

  test "Prefs load, save, and reload":
    type
      Lang = enum lEs, lEn
      Prefs = object
        lang: Lang
        name: Option[string]
    let path = getTempDir() / "nimkdl_prefs_test.kdl"
    removeFile(path)
    var p = initKPrefs(path, Prefs(lang: lEn))
    check p.content == Prefs(lang: lEn)
    p[lang] = lEs
    p[name] = some("Pat")
    p.save()
    check initKPrefs(path, Prefs(lang: lEn)).content == Prefs(lang: lEs, name: some("Pat"))
    p.removeFile()
    check not fileExists(path)

  test "Floats print as written until changed in code":
    var doc = parseKdl("node 1e10 1.23E+1000 1.23E-1000 2.5")
    check doc[0].args.mapIt(it.pretty()) == @["1E+10", "1.23E+1000", "1.23E-1000", "2.5"]
    check doc[0].args[1].kFloat() == Inf
    check doc[0].args[0] == initKFloat(1e10)

    doc[0].args[0].setFloat(2e10)
    check doc[0].args[0].pretty() == "2.0E+10"

  test "Nodes carry their source spans":
    let doc = parseKdl("a 1\n\n  (t)b {\n    c; d\n  }\n", "x.kdl")
    check doc[0].span.line == 1 and doc[0].span.col == 1
    check doc[1].span.line == 3 and doc[1].span.col == 3
    check doc[1].children[0].span.line == 4 and doc[1].children[0].span.col == 5
    check doc[1].children[1].span.line == 4 and doc[1].children[1].span.col == 8
    check doc[1].children[1].span.file == "x.kdl"
    check doc == parseKdl("a 1\n(t)b { c; d; }")

  test "Parse errors locate the first error":
    try:
      discard parseKdl("a {\n  b #maybe\n}\n", "bad.kdl")
      check false
    except KdlParserError as e:
      check e.file == "bad.kdl"
      check e.line == 2
      check e.col > 0
      check "at bad.kdl:2:" in e.msg

suite "README":
  # Issue #1: the README's examples had drifted from the API
  let root = currentSourcePath().parentDir().parentDir()
  let readme = readFile(root / "README.md").replace("\r\n", "\n")
  let blocks = readme.split("```nim\n")[1 .. ^1]
  check blocks.len > 0
  for i, chunk in blocks:
    test "Example " & $(i + 1) & " compiles":
      let file = getTempDir() / "nimkdl_readme_" & $(i + 1) & ".nim"
      writeFile(file, chunk.split("```")[0])
      let (output, code) = execCmdEx(getCurrentCompilerExe().quoteShell &
        " check --hints:off --path:" & quoteShell(root / "src") & " " & file.quoteShell)
      if code != 0:
        echo output
      check code == 0
      removeFile(file)
