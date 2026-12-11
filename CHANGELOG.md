# Changelog

## [2.2.0] - 2026-12-11

### Added
- Parsed nodes carry a `span` with their file, line, and column. `==` ignores
  it, so nodes still compare by content.
- `KdlParserError` has `file`, `line`, and `col` fields locating the first error.
- `parseKdl` takes an optional `path`, used in spans and error messages.
  `parseKdlFile` passes its path, so its errors read `at path:line:col`.

## [2.1.3] - 2026-12-11

### Fixed
- `kdl/prefs` compiles again. Its `stream` option is ignored.

### Changed
- The docs workflow can deploy to GitHub Pages and run by hand.

## [2.1.2] - 2026-12-11

### Fixed
- Integers beyond int64 parse as `KBigInt` instead of crashing.
- Hex, octal, and binary literals that fit in int64 parse as integers, so
  `kInt` and the decoder accept them.
- Signed hex, octal, and binary literals such as `-0x10` parse.
- Strings accept `\u{...}` escapes of control characters and bidi marks.
- `pretty` escapes names, keys, and tags that contain quotes, backslashes, or
  control characters, and quotes `true`, `false`, and `null`.
- Built values equal parsed ones: `initKVal(1) == parseKdl("n 1")[0].args[0]`.
- The decoder reads enums from parsed integers.
- Integer accessors, setters, and `get` raise `KdlError` when a value doesn't
  fit, instead of crashing with `RangeDefect`.
- Accessor errors name the kinds involved: "expected a string, got an
  integer".
- Parse errors report the first problem, not a cascade of knock-on errors.
- `inline` prints KDL; it printed Nim object dumps for each node.
- `setTo` converts between number kinds, as documented.
- `nimble docs` runs again.
- On Nim 2.0, `Option` fields now decode and encode; they always came back
  `none`.

### Changed
- The parser no longer allocates for whitespace, copies subtrees as it
  returns, or parses arguments twice.
- `pretty` and `$` write into one buffer, so deep nesting no longer slows
  them down.
- Removed the unused `kdl/format` and `kdl/internal_types` modules.
- Dropped `-d:danger`, `-march=native`, and `-ffast-math` from the nimble
  file. `-ffast-math` printed `#nan` as `nan`.
- CI tests Nim 2.0.0, stable, and devel on Linux and Windows.
- Synced the test suite with kdl-org/kdl. Three float-formatting tests are
  skipped as known differences.
- Corrected the README's compliance and performance figures.

## [2.1.1] - 2026-10-18

### Changed
- Relaxed `graphemes` and `unicodedb` from exact pins to lower bounds
  (`>= 0.12.0`, `>= 0.13.0`) so downstream projects can resolve newer
  versions, e.g. alongside `regex >= 0.26.1`. Tested with unicodedb 0.13.2
  and 0.14.1.

## [2.0.0] - 2025-12-23

### Initial Release
- Forked from kdl-nim with 98.4% KDL 2.0 spec compliance (673/684 tests)
- Full KDL 2.0 feature support
- Unicode-first design
- Production-ready parser

### Known Limitations
- Float64 precision limits (±1.7E+308)
- Float formatting differences (1e10 → 1.0E+10)
- One complex multiline string edge case
