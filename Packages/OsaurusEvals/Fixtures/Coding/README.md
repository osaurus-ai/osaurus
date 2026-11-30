# Coding fixtures

Vendored snapshots of small, permissively licensed, stdlib-only Python projects
used by `Suites/Coding`. Each base keeps its upstream `LICENSE`. Regenerate and
validate with `python3 scripts/evals/build-coding-fixtures.py` (base suites
green, every case red); `--check` validates the committed tree only.

| Base | Upstream | Commit | License |
| --- | --- | --- | --- |
| `more-itertools/` | github.com/more-itertools/more-itertools | `e3f79f4f` | MIT |
| `markdown/` | github.com/Python-Markdown/markdown | `5609061b` | BSD-3-Clause |
| `pyparsing/` | github.com/pyparsing/pyparsing | `810199f8` | MIT |

`cases/<case>/` holds the files a case overrides on top of its base. Each one
reintroduces the pre-fix logic of a real upstream bug-fix commit:

| Case | Upstream fix reverted |
| --- | --- |
| `mi-numeric-range-huge` | more-itertools `c629214` |
| `mi-running-minmax-ties` | more-itertools `d992be0` |
| `mi-three-suite-failures` | more-itertools `71e070b`, `fbd5513`, `6b1907d` |
| `md-toc-bare-id` | Python-Markdown `dc26ab5` |
| `md-setext-mixed-underline` | Python-Markdown `ddead47` |
| `md-uneven-backticks` | Python-Markdown `59f6dbc` |
| `pp-parse-action-tuple-name` | pyparsing `65d5035` |
| `pp-located-leading-whitespace` | pyparsing `0a2d906` |

Local changes to the bases: Python-Markdown drops `tests/test_apis.py` (needs
PyYAML) and gains a minimal `Markdown-0.0.0.dist-info/` so extension short
names resolve through entry points without an install; pyparsing keeps only the
test modules and `examples/` files its unit suite imports.
