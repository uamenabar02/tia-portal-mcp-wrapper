# Third-party notices

This repository is a wrapper layer built around third-party components. The
code written for this repository is MIT-licensed (see `LICENSE`). The
components below keep their own licenses.

## Upstream TIA Portal MCP server (`vendor/upstream/`)

`vendor/upstream/TiaMcpServer.dll`, `TiaMcpServer.Contracts.dll` and
`vendor/upstream/openness-worker/TiaMcpServer.OpennessWorker.exe` (plus their
.NET dependencies) are binaries from the **TiaMcpServer** project by
Łukasz Czarnacki — https://github.com/Czarnak/tia-portal-mcp — used here as
the upstream MCP server for 19 of the exposed tools. They are redistributed
under the MIT License:

```
MIT License

Copyright (c) 2026 Łukasz Czarnacki

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN ACCOUNT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE
OR OTHER DEALINGS IN THE SOFTWARE.
```

The bundled .NET runtime libraries in `vendor/upstream/` are Microsoft
components distributed under the MIT License as part of the upstream package.

## Python `snap7` / S7 client (not redistributed here)

`tools/s7/s7_debug.py` contains our own live-debugging code, but it imports a
vendored pure-Python `snap7` package that was used locally without a license
file. That package is therefore **excluded from this repository**
(`tools/s7/snap7/` is gitignored). To use `s7_debug.py`, place a compatible
`snap7` package next to it (`tools/s7/snap7/`) or install one that exposes
the classic `snap7.client.Client` API. `tools/s7/generate_config.py` is our
own code and has no third-party dependency beyond the Python standard library.

## Siemens documentation corpus (not redistributed here)

The offline documentation search (`tia_portal_docs_search` /
`tia_portal_docs_read`) reads a **locally built** copy of the Siemens TIA
Portal Information System. The corpus itself is copyrighted documentation of
Siemens AG (source: docs.tia.siemens.cloud) and is **not** included in this
repository — it is gitignored (`tia_docs_full/`). `scripts/siemens-docs/`
contains only our build scripts and a generated book index (titles and
canonical online links). Build your own corpus locally; see
`scripts/siemens-docs/README.md`.

## Trademarks

Siemens, SIMATIC, TIA Portal, STEP 7, WinCC and PLCSIM are trademarks of
Siemens AG. This project is not affiliated with or endorsed by Siemens AG or
by the upstream TiaMcpServer author.
