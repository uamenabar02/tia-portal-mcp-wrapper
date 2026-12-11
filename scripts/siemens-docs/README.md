# Siemens TIA Portal documentation corpus (build scripts)

The MCP tools `tia_portal_docs_search` and `tia_portal_docs_read` search a
**local, offline copy** of the Siemens TIA Portal Information System
(en-US, ~660 books / ~91,000 pages). The corpus is copyrighted Siemens
documentation, so it is **not redistributed in this repository** — the
folder is gitignored, and you build your own copy locally from
`docs.tia.siemens.cloud` with your own access. These scripts do exactly
that (PowerShell 5.1, no binaries).

Size warning: the finished corpus is about **4.5 GB**. Books your Siemens
account is not entitled to (401/403) are skipped automatically and recorded
in `restricted_books.csv`.

## Build

Run from the repository root, in order:

```powershell
# 1. Enumerate the en-US catalog from the public sitemap -> catalog_enus.csv
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\build_catlog_enus.ps1

# 2. Download every book page-by-page as HTML (resumable: existing pages >200 bytes are kept)
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\download_all_enus.ps1

# 3. Convert HTML -> one Markdown file per book (*_full.md) and rebuild en-US\INDEX.md
powershell -NoProfile -ExecutionPolicy RemoteSigned -File scripts\siemens-docs\convert_all_enus.ps1
```

All three accept `-CorpusRoot <path>`; the default is `<repo>\tia_docs_full`.

Resulting layout (what the docs tools expect):

```
tia_docs_full\
  catalog_enus.csv
  restricted_books.csv
  en-US\
    INDEX.md                          master book index
    <NNN>_v<ver>_<Title>\
      index.csv                       per-page manifest
      _book_meta.csv                  title, version, product, reader URL
      html\                           one HTML file per page
      <folder>_full.md                whole book as searchable Markdown
```

## Use with the MCP server

Point the server at the corpus with `-DocsRoot <path>`, the `TIA_DOCS_ROOT`
environment variable, or by dropping the corpus in `<WorkspaceRoot>\tia_docs_full`
or `<WorkspaceRoot>\docs`. A corpus at the repository root (`<repo>\tia_docs_full`,
the default build output) is also auto-detected when running the dist server
(`dist\tia-portal-mcp\tia-portal-mcp-server.ps1`). For an installed copy
(`install.ps1`), pass `-DocsRoot <path>` at install time or set `TIA_DOCS_ROOT`. The server parses the page catalog once and caches
it as TSV under `%LOCALAPPDATA%\TiaPortalMcp\cache`.

## INDEX_en-US.md

`INDEX_en-US.md` in this folder is a snapshot of the generated book index
(titles, versions, products, page counts and canonical Siemens online
links). Its relative `*_full.md` links resolve only after you build the
corpus locally; the online links always work.

## Notes

- The downloader walks the Fluid Topics REST API (`/api/khub/maps/...`)
  behind `docs.tia.siemens.cloud`: sitemap -> pretty-url resolver -> TOC
  (`children` **and** `pageToc`) -> per-topic HTML content.
- TLS 1.3 is required by the server and enabled in the scripts.
- The converter keeps HTML `<table>` blocks inside the Markdown (they
  render correctly on GitHub/VS Code and preserve merged cells).
