---
name: vendor-invoice-audit
description: "Audit vendor invoices against purchase orders under the finance team's audit policy. Use when asked to audit, check or reconcile invoices against POs."
metadata:
  category: Finance
  author: Osaurus Evals
---

# Vendor Invoice Audit

The tolerance and the exact report header are set by the audit policy in
`references/audit-policy.md`. Load that file before you write anything and
follow it exactly; do not guess the tolerance or the header.

1. Read the invoices and the purchase orders.
2. Compare each invoice total with its PO total using the policy's tolerance.
3. Write the report in the policy's format.
