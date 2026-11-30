# Synthetic business-document datasets

`generate.py` builds seeded, labeled synthetic datasets for classification
tests and benchmarking: emails, sales leads, bank statements, contracts and
document images. The text datasets need only the Python standard library. The
images and rendered statements need Pillow, so install it first:

```bash
python3 -m pip install Pillow
```

```bash
python3 scripts/synthetic-data/generate.py --out build/synthetic-data --seed 42 --render-statements
```

Without Pillow the script stops with an error before writing anything. Pass
`--images 0` (and leave out `--render-statements`) to build only the text
datasets. When it finishes, the script prints the full path of each output
folder. `build/` is git-ignored, so the files won't show up in git status.

| Dataset | File | Labels |
| --- | --- | --- |
| Emails | `emails/emails.jsonl` | `category` (10 classes, imbalanced), `priority`, `sentiment`, `is_spam_or_phish`, `requires_reply`, extracted `entities` |
| Sales leads | `leads/leads.csv` | `label` hot/warm/cold/disqualified from a latent score; `near_boundary` marks hard rows |
| Bank statements | `bank_statements/statements.jsonl`, `transactions.csv`, `rendered/*.png,pdf` | per-transaction `label` (13 categories), `anomaly` (duplicate, foreign, overdraft), balances that reconcile |
| Contracts | `contracts/contracts.jsonl`, `text/*.txt` | `label` (8 types), multi-label `clauses` (10), extracted `attributes` (governing law, notice days, caps, …) |
| Document images | `images/*.png,jpg`, `labels.jsonl` | `label` (8 classes), `degradation` clean/scan/photo |

Every record has a stable `split` (train/val/test, hashed from the id) and a
`manifest.json` records the seed, version, class distributions and file hashes.

Options:

- `--seed`: the same seed and generator version give byte-identical text data.
- `--hard-ratio` (default 0.15): mixes in distractor sentences, generic
  contract titles, uninformative transaction descriptors and photo-like
  image degradation. Rows are flagged (`hard_case`, `near_boundary`,
  `ambiguous_descriptor`, `degradation`) so you can score them separately.
- `--label-noise` (default 0): flips this fraction of labels on purpose. The
  real label stays in `true_*` and `label_noise_applied` marks the flipped rows.
- Counts: `--emails --leads --statements --contracts --images`.

All identifiers are fake: `example.*` domains, 555-01xx phone numbers,
fictional banks, masked account numbers.

## Limits

Template-generated text has less variety than real data. A model can learn the
templates, so the high scores here are an upper bound. Use these sets for
pipeline tests, regressions and labeled smoke benchmarks. Before you trust a
model's accuracy, check it against a public real-world set:

- Emails: Enron corpus, SpamAssassin public corpus
- Contracts: CUAD (clause labels), LEDGAR (provision classification), ContractNLI
- Document images: RVL-CDIP (16 classes), FUNSD (forms), SROIE / CORD (receipts)
- Transactions: PaySim, IBM AML synthetic transactions
- Leads: Kaggle lead-scoring datasets

To get more variety, run the generated labels through an LLM as rewrite seeds.
Keep the label fixed and change only the wording, then check a sample by hand.
