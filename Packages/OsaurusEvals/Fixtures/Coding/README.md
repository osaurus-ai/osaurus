# Coding fixtures

Projects used by `Suites/Coding`. Regenerate and validate with
`python3 scripts/evals/build-coding-fixtures.py` (base suites green, every
upstream case red, and every case's `commands` passing on the solved tree but
not on the tree the agent gets); `--check` validates the committed tree only.

## Upstream bases

Vendored snapshots of small, permissively licensed, stdlib-only Python
projects. Each base keeps its upstream `LICENSE`.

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

## Local bases

Small projects written for Osaurus, with no dependencies beyond Node, bash or
the Python standard library, so the set covers more than Python bug fixes.

| Base | Language | Suite |
| --- | --- | --- |
| `js-ledger/` | JavaScript (CommonJS) | `node --test` |
| `shell-tools/` | bash | `bash tests/run.sh` |
| `py-inventory/` | Python | `python3 -m unittest discover -s tests -t .` |

| Case | What the override does |
| --- | --- |
| `js-csv-quoted-comma` | CSV parser splits on every comma |
| `js-cents-rounding` | amounts go through `parseFloat` and `Math.floor` |
| `js-currency-option` | removes `--currency` from the command line, report and formatter |
| `sh-backup-spaces` | loops over `ls` with unquoted variables |
| `sh-check-hides-failure` | drops `pipefail`, so `tee` hides the build's status |
| `py-location-field` | removes the location field from the model, storage and command line |

The build cases (`build-todo-cli`, `build-js-slugify`) start from an empty
folder; their reference solutions live in `scripts/evals/coding-references/`
and are never copied into a workspace.
