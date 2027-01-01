## Unreleased

## 3.4.0 (2027-01-01)

### Features

* **Batch Editing**: Added `TomlElixir.Document.batch/2` and `batch!/2` to apply ordered puts, updates, and deletes with one final document validation.

### Performance

On `bench/fixtures/5mb-mixed.toml`, average decode time fell from 334.71 ms to 143.57 ms (57% less time), and allocations per decode fell from 93.24 MB to 27.28 MB (71% fewer bytes). Benchee reports total allocations per decode. Peak memory was not measured. Results vary by input and machine.

Run `mise x -- mix run bench/decode.exs` to benchmark locally. The final run used Elixir 1.20.4 and Erlang/OTP 29.1.2 on Linux with an AMD Ryzen 9 5900X.

* **Decoding**: Reduced temporary allocations when scanning keys, strings, and scalar values. Plain strings skip the segment list. Multiline strings keep line feeds and embedded quotes in the same source slice. Simple assignments skip the key path list. Two- and three-part dotted keys skip temporary reversed lists, and space-separated datetimes use a single source slice.
* **Collection Parsing**: Skip repeated delimiter checks for arrays and inline tables, and restore arrays of tables to source order while converting their entries.
* **Table Decoding**: Reuse completed arrays and leaf maps, store less validation metadata, and build small tables in one step when their keys have distinct first segments. Defer building nested maps for dotted keys until needed. Reuse header state across assignments in the same table.
* **Scalar Parsing**: Parse short decimal integers directly from the input, skip numeric classification for dates and times, classify other numbers in one pass, skip redundant digit checks for prefixed integers, and construct dates and times directly from their numeric fields. Date validation skips temporary ranges, and datetimes no longer require intermediate date and time structs.
* **Document Parsing**: Capture formatting during decoding and expand arrays and inline tables only when editing them.

## 3.3.0 (2026-10-26)

### Features

* **Format-Preserving Documents**: Added `TomlElixir.Document` for editing TOML without rewriting it. `parse/2` keeps the source text, so an unedited document renders back byte for byte, comments and value formatting included. `put/3`, `update/3`, and `delete/2` change values, array elements, and inline table entries while leaving the rest of the document as written. `put/3` also adds new keys, tables, array elements, and array of tables entries next to related content, creating missing parent tables. Putting a map on an existing table, or a list of maps on an array of tables, updates it key by key, so unchanged keys keep their text and comments; putting an equal value leaves the document unchanged. `delete/2` also removes tables, their subtables, and array of tables entries, keeping a parent table that only the deleted content defined. Every edit is re-validated with the decoder. `decode/2` and `encode/2` are unchanged.
* **Error Locations**: `TomlElixir.Parser.Error` now includes `line`, `column`, and `offset` fields, and its message ends with the line and column. Positions are computed only after a failure, so successful decoding does no extra work.
* **Key Conversion**: Added a `:keys` decode option. `:atoms!` converts keys to existing atoms and fails on unknown keys instead of creating atoms; a 1-arity function supports explicit mappings. Conversion runs after duplicate-key validation, and keys that convert to the same term fail instead of overwriting each other. The default `:strings` path is unchanged.
* **Decode Transforms**: Added a `:transform` decode option. The callback receives each value's key path and value, children before parents, so it can convert strings to known values, validate settings, or build structs from tables. Raising in the callback returns an error naming the path. Decoding without the option is unchanged.
* **Encoder Formatting Options**: Added `multiline_arrays: true` to write one array element per line, and `inline_tables: [path, ...]` to write selected tables or arrays of tables as inline values. Default output is unchanged.
* **Iodata Encoding**: Added `encode_to_iodata/2` and `encode_to_iodata!/2`, which return the serializer output as iodata for APIs such as `File.write/3` that accept it. They share the serializer and errors of `encode/2`. This is not streaming encoding; the whole output is still built in memory.
* **Encoding Error Paths**: Encoding failures now return or raise `TomlElixir.Encoder.Error` with a `path` to the failing value, such as `["servers", 1, "port"]`. Previously the underlying exception, such as `RuntimeError` or `Protocol.UndefinedError`, was returned directly; its message is kept in `reason`.

## 3.2.1 (2026-10-07)

### Fixes

* **ESC escape versioning**: Reject `\e` in basic strings and quoted keys under TOML 1.0.0 while retaining TOML 1.1.0 support. The `\u001B` escape remains valid in both versions.
* **Literal U+FEFF**: Accept literal U+FEFF in strings, quoted keys, and comments in both TOML versions, preserving string and key content and restoring value and key encode/decode round trips. Encoder output is unchanged. Strip only one document-leading BOM; invalid U+FEFF placements remain rejected.

## 3.2.0 (2026-09-26)

### Fixes

* **Zero offset**: Fixes zero offset datetime parsing

### Performance

* **Faster Decoding**: Compared with 3.1.0, reduced median decode time for the zero-offset-normalized 5 MB fixture from 2.85 s to 327.38 ms and for `bench/fixtures/example.toml` from 0.99 ms to 124.61 μs. Reduction counts decreased from 99.39 M to 19.87 M and from 99.54 K to 22.44 K, respectively.
* **Lower Decode Allocations**: Compared with 3.1.0, reduced allocations for the zero-offset-normalized 5 MB fixture from 1.31 GB to 93.13 MB and for the example fixture from 1.33 MB to 83.28 KB.
* **Faster Encoding**: Compared with 3.1.0, reduced median encoding time for `bench/fixtures/5mb-mixed.toml` from 452.39 ms to 86.95 ms and allocations from 245.24 MB to 34.36 MB. The example fixture decreased from 186.15 μs to 16.38 μs, with allocations decreasing from 85.28 KB to 27.89 KB.
* **Faster Integer Decoding**: Compared with 3.1.0, reduced median decode time for a 2,000-integer document from 28.92 ms to 3.97 ms and allocations from 17.02 MB to 2.89 MB.

## 3.1.0 (2026-02-15)

### Features

* **Encoder Protocol**: Added `TomlElixir.Encoder` protocol to support encoding custom structs via `@derive`.
* **Derive Key Filtering**: Added JSON-style struct field filtering for `TomlElixir.Encoder` via `@derive {TomlElixir.Encoder, only: [...]}` and `@derive {TomlElixir.Encoder, except: [...]}`.

## 3.0.0 (2026-01-10)

### Breaking Changes

* **Renamed API**: `parse/2` and `parse!/2` have been renamed to `decode/2` and `decode!/2` for consistency with other Elixir data libraries.
* **Removed `parse_file`**: `parse_file/2` and `parse_file!/2` were removed. Use `File.read!/1` with `decode/2` instead.

### Features

* **TOML 1.0.0 and 1.1.0 Support**: Added full support for both TOML 1.0.0 and 1.1.0 specifications.
* **Encoding Support**: Added `encode/2` and `encode!/2` to convert Elixir maps back into valid TOML strings.
* **Specification Versioning**: Added `:spec` option to `decode/2` to allow choosing between `:"1.0.0"` and `:"1.1.0"` (default) compliance.
* **Improved Performance**: Internal refactoring for faster parsing.
* **Strict Validation**: Improved error reporting for invalid TOML documents.

## 2.0.1

* Fixed inline table parsing

## 2.0.0

* Full support for TOML 0.4.0 spec
* **to_map** option was removed due to need for map for validation

## 1.1.0

* Added parse_file/2 and parse_file!/2 functions
* More documentation to help using toml tuple list
* **Changed no_parse option to to_map**
  * no_parse option will be removed on 1.2 update

## 1.0.0

First release
