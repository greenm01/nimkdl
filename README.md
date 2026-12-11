# nimkdl

A KDL 2.0 document parser for Nim.

![Tests](https://img.shields.io/badge/spec%20tests-335%2F338-brightgreen)
![Nim](https://img.shields.io/badge/nim-2.0%2B-blue)
![License](https://img.shields.io/badge/license-MIT-green)

## Features

- Passes 335 of the 338 official KDL 2.0 tests (see below)
- Full Unicode support in identifiers, whitespace, and escapes
- Multiline strings, slashdash comments, and type annotations
- Integers of any size; values beyond int64 parse as `BigInt`
- Encoder and decoder for Nim objects
- Three dependencies: graphemes, unicodedb, and bigints

The three failing tests concern float output. `1e10` prints as `1.0E+10`,
where one test expects `1E+10`, and floats are 64-bit, so `1.23E+1000`
becomes `#inf` and `1.23E-1000` becomes `0.0`. The spec leaves number
formatting to the parser.

## Performance

Built with `-d:release`, nimkdl parses about 3 MB/s, or 17,000 parses a
second of the 238-byte `Cargo.kdl`. Most of that time goes to memory
allocation, which is the next thing to fix.

```bash
nim c -r -d:release benchmark.nim
```

[BENCHMARK_COMPARISON.md](BENCHMARK_COMPARISON.md) compares an older build
with kdl-rs. That build used `-ffast-math`, which nimkdl dropped because it
breaks `#nan`.

## Installation

```bash
nimble install nimkdl
```

## Quick Start

```nim
import std/options
import kdl

# Parse KDL from string
let doc = parseKdl("""
  server {
    host "localhost"
    port 8080
    ssl #true
  }
""")

# Access nodes and values
echo doc[0].name  # "server"
echo doc[0].children[0].args[0].kString()  # "localhost"
echo doc[0].children[1].args[0].kInt()  # 8080
echo doc[0].children[2].args[0].kBool()  # true

# Or use the navigation helpers
let server = doc.findNode("server").get
echo server.childString("host", "")  # "localhost"
echo server.childInt("port", 80)  # 8080

# Pretty print
echo doc.pretty()
```

## Examples

Check out the [`examples/`](examples/) directory for more detailed demonstrations:

- **[basic_usage.nim](examples/basic_usage.nim)** - Parsing, accessing values, type annotations
- **[config_file.nim](examples/config_file.nim)** - Reading and working with config files
- **[error_handling.nim](examples/error_handling.nim)** - Handling parse errors gracefully
- **[building_documents.nim](examples/building_documents.nim)** - Creating KDL programmatically

Run any example:
```bash
nim r examples/basic_usage.nim
```

## What is KDL?

KDL (pronounced "cuddle") is a document language with a focus on human readability and ease of authoring. It's similar to JSON but more flexible and pleasant to work with.

**Example KDL document:**
```kdl
package {
  name "my-app"
  version "1.0.0"
  authors "Alice" "Bob"

  dependencies {
    http "~>1.0"
    json-lib "^2.1.0"
  }
}

(dev)scripts {
  build "nim c -d:release src/main.nim"
  test "nimble test"
}
```

Learn more at [kdl.dev](https://kdl.dev)

## KDL 2.0 Features

nimkdl implements the complete KDL 2.0 specification:

### Type Annotations
```kdl
age (i32)25
price (f64)19.99
birthday (date)"2000-01-01"
```

### Keyword Values
Use `#` prefix for language keywords:
```kdl
node #true #false #null #inf #-inf #nan
```

### Raw Strings
```kdl
path #"C:\Users\Alice\Documents"#
regex #"[a-z]+"#
```

### Multiline Strings with Dedentation
```kdl
description """
  This is a multiline string.
  Leading indentation is automatically removed.
  """
```

### Slashdash Comments
Comment out nodes, arguments, or properties:
```kdl
server {
  host "localhost"
  /-port 8080       // Commented out
  /-ssl #true       // Also commented
}

/-database {        // Entire node commented
  host "db.local"
}
```

## Advanced Usage

### Encoding/Decoding Nim Objects

```nim
import kdl

type
  Config = object
    server: ServerConfig
    database: DatabaseConfig

  ServerConfig = object
    host: string
    port: int
    ssl: bool

  DatabaseConfig = object
    driver: string
    host: string
    port: int

# Encode Nim object to KDL
let config = Config(
  server: ServerConfig(host: "localhost", port: 8080, ssl: true),
  database: DatabaseConfig(driver: "postgres", host: "db.local", port: 5432)
)

let doc = encodeKdlDoc(config)
echo doc.pretty()

# Decode KDL to Nim object
let loaded = parseKdl(doc.pretty()).decodeKdl(Config)
assert loaded == config
```

### Building Documents Programmatically

```nim
import kdl

let doc = toKdlDoc:
  server(host = "localhost", port = 8080):
    ssl(true)
    workers(4)

  timeout[i32](30)
  users("alice", "bob")

echo doc.pretty()
```

### XiK and JiK

Convert between KDL and XML/JSON (these modules are not re-exported by `import kdl`):

```nim
import std/[json, xmlparser, xmltree]
import kdl, kdl/[xik, jik]

# XML-in-KDL
let xml = parseXml("<html><body><p>Hello, World!</p></body></html>")
let xikNode = xml.toKdl()
echo xikNode.pretty()
echo xikNode.toXml()

# JSON-in-KDL
let data = parseJson("""{"name": "Alice", "age": 30}""")
let jikNode = data.toKdl()
echo jikNode.pretty()
echo jikNode.toJson()
```

For complete API reference, generate documentation locally:
```bash
nimble docs
```

Or view the inline documentation in the source files.

## Credits

Core parser rewritten for KDL 2.0 spec compliance with [Claude Code](https://claude.com/claude-code).

Built upon the foundation of [kdl-nim](https://github.com/Patitotective/kdl-nim) by Patitotective, which provides the encoder, decoder, XiK/JiK, and type system infrastructure.

## License

MIT - See LICENSE file
