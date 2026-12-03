# float-legal-mcp

Read-only MCP (Model Context Protocol) server for Korean law lookup via the Ministry of Government Legislation Open API (법제처 국가법령정보센터 DRF). Communicates over stdio using newline-delimited JSON-RPC 2.0, masks the OC key across outputs and logs, and enforces a strict HTTPS allowlist (`law.go.kr` / `www.law.go.kr` DRF endpoints only) plus PII input filtering.

> **Disclaimer:** 이 도구는 법령·판례 원문을 조회할 뿐이며, 결과는 법률 자문이 아니다 (not legal advice).

## Requirements

- Python 3.9+
- Python standard library only (no third-party packages required)

## Getting an OC Key (OC 키 신청)

Each user must register and request their own personal OC (Open API) key at <https://open.law.go.kr> (사용자가 자기 OC 키를 신청해야 합니다). No API key is bundled.

## Tools (10 Read-Only Tools)

| Tool | Description | Key Parameters |
| --- | --- | --- |
| `law_search` | Search current statutes by name (현행 법령명 검색, `target=law`) | `name` |
| `law_article` | Fetch exact article or addendum text with effective date and MST (`target=eflaw`) | `law`, `article`, `as_of` (optional, `YYYYMMDD`), `addendum_no` (optional) |
| `law_history` | List statute revision versions (`target=eflaw`) or per-article change history (`target=lsJoHstInf`) | `law`, `article` (optional) |
| `law_find` | Find articles and addenda matching a keyword inside a statute (up to 20 hits) | `law`, `keyword`, `as_of` (optional) |
| `case_search` | Search court precedents by body keywords (판례 본문 검색, `target=prec`) | `keywords`, `court` (optional) |
| `case_lookup` | Look up a court precedent by exact case number (사건번호 조회, e.g. `2005도977`) | `case_no` |
| `case_text` | Fetch full text of a court precedent by serial ID (`target=prec`) | `id` |
| `decision_text` | Fetch decision/interpretation text (`expc` 법령해석례, `decc` 행정심판례, `ttSpecialDecc` 조세심판원, `ftc` 공정위, `ppc` 개보위, `detc` 헌재) | `domain`, `id` |
| `admrul_search` | Search current administrative rules (행정규칙: 지침·고시·예규·훈령, `target=admrul`) | `name` |
| `admrul_text` | Fetch administrative rule text in 6,000-character windows (`target=admrul`) | `id`, `find` (optional), `offset` (optional) |

## Environment Variables

- `LAW_OC_FILE`: Absolute path to a file containing your OC key (whitespace stripped, re-read on every request). Takes priority over `LAW_OC`. If set, a missing, empty, or unreadable file raises an error referencing only the file path.
- `LAW_OC`: Your OC key passed directly as an environment variable (used only when `LAW_OC_FILE` is unset).
- `LEGAL_MCP_LOG_DIR`: Optional absolute path for daily JSONL audit logs (`audit-YYYYMMDD.jsonl`, mode `0600`). Created with mode `0700` if missing; accepted only when it is a non-symlink directory with mode `0700` owned by the current user (otherwise the server refuses to start). Defaults to the in-package `logs/` directory when unset.

## Running the Server

```sh
LAW_OC_FILE=/path/to/oc-key python3 run_server.py
```

`run_server.py` works from any working directory when invoked with its path. Logs are written to `stderr`; JSON-RPC messages use `stdin`/`stdout`.

## Running Tests

Tests use Python's built-in `unittest` module and run completely offline against local fixtures. From the `float/legal-mcp` directory:

```sh
python3 -m unittest discover -s tests
```

To avoid generating `__pycache__` files while running tests:

```sh
python3 -B -m unittest discover -s tests
```

## License

MIT License (see the bundled `LICENSE` file).
