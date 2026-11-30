#!/usr/bin/env python3
"""Seeded generator for labeled synthetic business-document datasets.

Produces five datasets for classification tests and benchmarking:

  emails/          email text with category, priority, sentiment, entities
  leads/           CRM-style sales leads with a lead-quality label
  bank_statements/ statements + per-transaction category / anomaly labels
  contracts/       contracts with document type and clause-level labels
  images/          rendered document images with a document-class label

Design rules
  * Label first, content second: every record's ground truth is chosen before
    its text is written, so labels are correct by construction.
  * Deterministic: the same --seed and --version produce byte-identical text
    and labels, so benchmark numbers are comparable across runs.
  * Difficulty knobs: --hard-ratio mixes in ambiguous / distractor cases and
    --label-noise flips a known fraction of labels (recorded in the record as
    `label_noise_applied`) so you can measure robustness to noisy ground truth.
  * Safe identifiers only: example.* domains, 555-01xx phone numbers, fictional
    banks, masked account numbers. Nothing here is a real person or company.

Dependencies: Python 3.9+ standard library. Pillow is optional and is only
needed for images/ and for rendering statements as PNG/PDF.

Usage
  python3 scripts/synthetic-data/generate.py --out build/synthetic-data \
      --seed 42 --emails 500 --leads 1000 --statements 60 --contracts 120 \
      --images 400
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import random
import sys
from collections import Counter
from dataclasses import dataclass
from datetime import date, timedelta
from pathlib import Path

GENERATOR_VERSION = "1.0.0"

# ---------------------------------------------------------------------------
# Shared vocab
# ---------------------------------------------------------------------------

FIRST = ["Avery", "Jordan", "Priya", "Mateo", "Chen", "Fatima", "Liam", "Sofia",
         "Kwame", "Hana", "Diego", "Olivia", "Ravi", "Emma", "Noah", "Aisha",
         "Lucas", "Mei", "Tomas", "Zara", "Ethan", "Ingrid", "Omar", "Yuki",
         "Grace", "Samuel", "Leila", "Felix", "Nadia", "Marcus", "Elena", "Ibrahim"]
LAST = ["Nguyen", "Okafor", "Patel", "Garcia", "Kowalski", "Haddad", "Larsen",
        "Silva", "Tanaka", "Murphy", "Rossi", "Kim", "Andersen", "Mensah",
        "Fischer", "Dubois", "Novak", "Reyes", "Shah", "Bennett", "Ivanova",
        "Moreau", "Osei", "Lindqvist", "Costa", "Walsh", "Yamamoto", "Brooks"]
COMPANY_A = ["Northwind", "Bluepeak", "Cedar", "Ironleaf", "Lumen", "Harbor",
             "Quartz", "Summit", "Brightline", "Copperfield", "Evergreen",
             "Falcon", "Granite", "Helix", "Juniper", "Keystone", "Meridian",
             "Nimbus", "Orchard", "Pinnacle", "Redwood", "Sterling", "Tidewater"]
COMPANY_B = ["Analytics", "Logistics", "Labs", "Health", "Foods", "Systems",
             "Manufacturing", "Retail", "Capital", "Energy", "Robotics",
             "Media", "Partners", "Supply Co.", "Software", "Dynamics"]
SUFFIX = ["Inc.", "LLC", "Ltd.", "GmbH", "Corp.", "Group"]
INDUSTRIES = ["Software", "Healthcare", "Manufacturing", "Retail", "Finance",
              "Logistics", "Education", "Energy", "Media", "Hospitality",
              "Construction", "Nonprofit"]
CITIES = [("Austin", "TX"), ("Denver", "CO"), ("Portland", "OR"), ("Raleigh", "NC"),
          ("Columbus", "OH"), ("Madison", "WI"), ("Tampa", "FL"), ("Boise", "ID"),
          ("Phoenix", "AZ"), ("Albany", "NY"), ("Sacramento", "CA"), ("Nashville", "TN")]
STREETS = ["Maple Ave", "Oak St", "Harbor Blvd", "Pine Rd", "Elm Ct", "Market St",
           "Lakeview Dr", "Commerce Way", "River Rd", "Station Sq"]
PRODUCTS = ["Data Platform", "Fleet Tracker", "Payroll Suite", "Inventory Cloud",
            "Analytics Pro", "Support Desk", "Security Gateway", "Scheduling Hub"]
STATES_LAW = ["Delaware", "New York", "California", "Texas", "Illinois",
              "Washington", "Massachusetts", "England and Wales", "Ontario"]


@dataclass
class Person:
    first: str
    last: str
    company: str
    domain: str
    title: str

    @property
    def name(self) -> str:
        return f"{self.first} {self.last}"

    @property
    def email(self) -> str:
        return f"{self.first.lower()}.{self.last.lower()}@{self.domain}"


class Gen:
    """Wraps a seeded RNG with helpers for fake-but-safe identifiers."""

    def __init__(self, seed: int):
        self.r = random.Random(seed)

    def pick(self, seq):
        return self.r.choice(seq)

    def weighted(self, items: dict):
        keys = list(items)
        return self.r.choices(keys, weights=[items[k] for k in keys], k=1)[0]

    def company(self) -> str:
        return f"{self.pick(COMPANY_A)} {self.pick(COMPANY_B)} {self.pick(SUFFIX)}"

    def domain_for(self, company: str) -> str:
        slug = "".join(c for c in company.split()[0].lower() if c.isalnum())
        return f"{slug}.example.{self.pick(['com', 'net', 'org'])}"

    def person(self, company: str | None = None, title: str | None = None) -> Person:
        company = company or self.company()
        return Person(self.pick(FIRST), self.pick(LAST), company, self.domain_for(company),
                      title or self.pick(["Operations Manager", "VP Sales", "CFO",
                                          "IT Director", "Procurement Lead", "Founder",
                                          "Office Manager", "Head of Finance", "COO"]))

    def phone(self) -> str:
        # 555-0100..0199 is reserved for fiction in the NANP.
        return f"({self.r.randint(200, 989)}) 555-01{self.r.randint(0, 99):02d}"

    def address(self) -> str:
        city, st = self.pick(CITIES)
        return f"{self.r.randint(10, 9999)} {self.pick(STREETS)}, {city}, {st} {self.r.randint(10000, 99999)}"

    def money(self, lo: float, hi: float, log: bool = False) -> float:
        if log:
            return round(math.exp(self.r.uniform(math.log(lo), math.log(hi))), 2)
        return round(self.r.uniform(lo, hi), 2)

    def date_between(self, start: date, end: date) -> date:
        return start + timedelta(days=self.r.randint(0, (end - start).days))

    def ref(self, prefix: str, n: int = 6) -> str:
        return f"{prefix}-{self.r.randint(10 ** (n - 1), 10 ** n - 1)}"


def split_for(idx_key: str, train=0.7, val=0.15) -> str:
    """Stable split assignment from the record id (independent of RNG order)."""
    h = int(hashlib.sha256(idx_key.encode()).hexdigest()[:8], 16) / 0xFFFFFFFF
    return "train" if h < train else ("val" if h < train + val else "test")


def maybe_flip(g: Gen, label: str, classes: list[str], rate: float) -> tuple[str, bool]:
    if rate > 0 and g.r.random() < rate:
        return g.pick([c for c in classes if c != label]), True
    return label, False


# ---------------------------------------------------------------------------
# Emails
# ---------------------------------------------------------------------------

EMAIL_CLASSES = {
    # class: relative frequency (imbalanced on purpose, like a real inbox)
    "sales_inquiry": 14, "support_request": 16, "invoice_billing": 12,
    "meeting_scheduling": 12, "newsletter_marketing": 14, "phishing": 6,
    "hr_internal": 8, "legal_compliance": 5, "shipping_order_update": 9,
    "personal_social": 4,
}


def email_body(g: Gen, cls: str, sender: Person, rcpt: Person, hard: bool) -> tuple[str, str, dict]:
    """Returns subject, body, extracted entities for a given class."""
    ent: dict = {}
    product = g.pick(PRODUCTS)
    amt = g.money(120, 48000, log=True)
    d = g.date_between(date(2026, 1, 5), date(2026, 12, 18))
    if cls == "sales_inquiry":
        seats = g.r.randint(5, 900)
        ent.update(product=product, seats=seats, company=sender.company)
        subj = g.pick([f"Pricing for {product}", f"Quote request - {seats} seats",
                       f"Interested in {product} for {sender.company.split()[0]}"])
        body = (f"Hi {rcpt.first},\n\nI'm {sender.title} at {sender.company.rstrip('.')}. We're evaluating "
                f"{product} for roughly {seats} users and would like pricing and a short demo. "
                f"Our current contract renews in {g.pick(['Q1', 'Q2', 'Q3', 'Q4'])}, so timing matters.\n\n"
                f"Could you send a quote and some availability next week?")
    elif cls == "support_request":
        code = g.ref("ERR", 4)
        ent.update(product=product, error_code=code, ticket=g.ref("TCK"))
        subj = g.pick([f"{product} not syncing", f"Error {code} after update",
                       f"Urgent: users locked out of {product}"])
        body = (f"Hello support,\n\nSince this morning {product} shows error {code} when our team "
                f"tries to {g.pick(['export reports', 'log in', 'sync records', 'upload files'])}. "
                f"About {g.r.randint(2, 60)} users are affected. We've cleared caches and restarted. "
                f"Please advise; this is blocking {g.pick(['month-end close', 'a client delivery', 'payroll'])}.")
    elif cls == "invoice_billing":
        inv = g.ref("INV")
        ent.update(invoice_number=inv, amount=amt, due_date=d.isoformat())
        subj = g.pick([f"Invoice {inv}", f"Payment reminder: {inv}", f"Billing question on {inv}"])
        body = (f"Hi {rcpt.first},\n\nPlease find invoice {inv} for ${amt:,.2f}, due {d:%B %d, %Y}. "
                f"Payment terms are Net {g.pick([15, 30, 45, 60])}. Remittance details are on the invoice. "
                f"Let me know if the PO number needs to change.")
    elif cls == "meeting_scheduling":
        ent.update(proposed_date=d.isoformat(), time=f"{g.r.randint(8, 16)}:{g.pick(['00', '30'])}")
        subj = g.pick(["Can we find 30 minutes?", f"Rescheduling our {d:%A} call",
                       "Quarterly review - scheduling"])
        body = (f"Hi {rcpt.first},\n\nWould {d:%A, %B %d} at {ent['time']} work for a "
                f"{g.pick([30, 45, 60])}-minute call to go over {g.pick(['the rollout plan', 'Q3 numbers', 'the renewal', 'hiring'])}? "
                f"Happy to move it if another slot is easier.")
    elif cls == "newsletter_marketing":
        pct = g.pick([10, 15, 20, 25, 30, 40])
        ent.update(discount_pct=pct)
        subj = g.pick([f"{pct}% off this week only", "Your November product roundup",
                       "5 ways teams are saving time this quarter"])
        body = (f"Hi there,\n\nThis month: new dashboards, faster exports and a customer story from "
                f"the {g.pick(INDUSTRIES).lower()} sector. For a limited time, get {pct}% off annual plans.\n\n"
                f"[Read more]  [Manage preferences]  [Unsubscribe]")
    elif cls == "phishing":
        fake = g.pick(["secure-verify", "account-update", "payroll-portal"]) + ".example.info"
        ent.update(suspicious_domain=fake, lure=g.pick(["password_expiry", "payment_failed", "gift_card", "ceo_wire"]))
        lure = {
            "password_expiry": "Your mailbox password expires in 24 hours. Verify your credentials to avoid losing access",
            "payment_failed": "Your last payment failed and your account will be suspended. Update your card details",
            "gift_card": "I need you to buy six gift cards for a client today and send me the codes. I'm in meetings, reply by email only",
            "ceo_wire": f"Please process an urgent wire of ${amt:,.2f} to a new vendor before end of day. Keep this confidential",
        }[ent["lure"]]
        subj = g.pick(["Action required", "URGENT - account notice", "Quick favor", "Final warning"])
        body = f"Dear user,\n\n{lure}: http://{fake}/login\n\nThank you,\nIT Service Desk"
    elif cls == "hr_internal":
        ent.update(topic=g.pick(["open_enrollment", "pto_policy", "onboarding", "review_cycle"]))
        subj = {"open_enrollment": "Benefits open enrollment closes Friday",
                "pto_policy": "Updated PTO carry-over policy",
                "onboarding": f"Welcome {g.pick(FIRST)} to the team",
                "review_cycle": "Mid-year review timeline"}[ent["topic"]]
        body = (f"Team,\n\n{subj}. Details are on the intranet HR page. Reach out to People Ops "
                f"with any questions before {d:%B %d}.\n\nThanks,\nPeople Operations")
    elif cls == "legal_compliance":
        ent.update(matter=g.pick(["DPA amendment", "subpoena", "GDPR data request", "contract redlines"]))
        subj = f"{ent['matter'].capitalize()} - response needed by {d:%b %d}"
        body = (f"{rcpt.first},\n\nAttached is the {ent['matter']} from {g.company()}. Counsel needs our "
                f"position by {d:%B %d, %Y}. Please do not forward outside the legal distribution list.")
    elif cls == "shipping_order_update":
        po = g.ref("PO")
        ent.update(order_number=po, tracking=f"1Z{g.r.randint(10 ** 9, 10 ** 10 - 1)}", eta=d.isoformat())
        subj = g.pick([f"Order {po} has shipped", f"Delivery update for {po}", f"{po}: delayed shipment"])
        body = (f"Your order {po} ({g.r.randint(1, 40)} items) is on its way. Tracking: {ent['tracking']}. "
                f"Estimated delivery {d:%B %d}.")
    else:  # personal_social
        subj = g.pick(["Dinner Saturday?", "Photos from the trip", "Happy birthday!"])
        body = (f"Hey {rcpt.first}!\n\n{g.pick(['Are you free this weekend?', 'Finally uploaded the photos.', 'Hope you have a great day.'])} "
                f"Let me know :)")

    if hard:
        # Distractors: borrow surface vocabulary from another class without
        # changing the true intent (e.g. a sales email that mentions an invoice).
        decoy = g.pick([
            "P.S. Your last invoice looked fine on our end.",
            "Also - can we schedule a quick call sometime?",
            "Unrelated, but the shipment arrived yesterday.",
            "FYI our legal team may want to review terms later.",
            "Click here to unsubscribe from these updates.",
        ])
        body += "\n\n" + decoy

    sign = f"\n\n{sender.name}\n{sender.title}, {sender.company}\n{g.phone()}"
    if cls not in ("phishing", "newsletter_marketing", "hr_internal", "shipping_order_update"):
        body += sign
    return subj, body, ent


EMAIL_META = {
    "sales_inquiry": ("normal", "positive"), "support_request": ("high", "negative"),
    "invoice_billing": ("normal", "neutral"), "meeting_scheduling": ("normal", "neutral"),
    "newsletter_marketing": ("low", "positive"), "phishing": ("high", "neutral"),
    "hr_internal": ("low", "neutral"), "legal_compliance": ("high", "neutral"),
    "shipping_order_update": ("low", "neutral"), "personal_social": ("low", "positive"),
}


def gen_emails(g: Gen, n: int, hard_ratio: float, noise: float) -> list[dict]:
    out = []
    classes = list(EMAIL_CLASSES)
    for i in range(n):
        cls = g.weighted(EMAIL_CLASSES)
        hard = g.r.random() < hard_ratio
        sender, rcpt = g.person(), g.person(company="Acme Example Co.")
        subj, body, ent = email_body(g, cls, sender, rcpt, hard)
        priority, sentiment = EMAIL_META[cls]
        if cls == "phishing":
            from_addr = f"no-reply@{ent['suspicious_domain']}"
        elif cls == "newsletter_marketing":
            from_addr = f"news@{sender.domain}"
        else:
            from_addr = sender.email
        label, flipped = maybe_flip(g, cls, classes, noise)
        rid = f"email-{i:06d}"
        out.append({
            "id": rid, "split": split_for(rid),
            "from": from_addr, "to": rcpt.email,
            "date": g.date_between(date(2026, 1, 1), date(2026, 11, 28)).isoformat(),
            "subject": subj, "body": body,
            "labels": {"category": label, "priority": priority, "sentiment": sentiment,
                       "is_spam_or_phish": cls == "phishing",
                       "requires_reply": cls in ("sales_inquiry", "support_request",
                                                 "meeting_scheduling", "legal_compliance")},
            "true_category": cls, "label_noise_applied": flipped, "hard_case": hard,
            "entities": ent,
        })
    return out


# ---------------------------------------------------------------------------
# Sales leads
# ---------------------------------------------------------------------------

LEAD_SOURCES = {"inbound_demo_request": 1.4, "webinar": 0.6, "referral": 1.2,
                "paid_search": 0.3, "trade_show": 0.4, "cold_list": -0.9,
                "content_download": 0.1, "partner": 0.9}


def gen_leads(g: Gen, n: int, hard_ratio: float, noise: float) -> list[dict]:
    """Labels come from a latent score so the task is learnable but noisy."""
    classes = ["hot", "warm", "cold", "disqualified"]
    out = []
    for i in range(n):
        company = g.company()
        p = g.person(company=company)
        employees = int(math.exp(g.r.uniform(math.log(3), math.log(20000))))
        source = g.pick(list(LEAD_SOURCES))
        budget_confirmed = g.r.random() < 0.35
        decision_maker = p.title in ("CFO", "Founder", "COO", "VP Sales", "Head of Finance")
        page_views = int(g.r.expovariate(1 / 8))
        email_opens = int(g.r.expovariate(1 / 3))
        days_since = int(g.r.expovariate(1 / 20))
        competitor = g.r.random() < 0.05
        student = g.r.random() < 0.04
        score = (LEAD_SOURCES[source] + 0.9 * budget_confirmed + 0.7 * decision_maker
                 + 0.35 * math.log1p(page_views) + 0.25 * math.log1p(email_opens)
                 + 0.3 * math.log10(employees) - 0.03 * days_since + g.r.gauss(0, 0.45))
        if competitor or student:
            truth = "disqualified"
        elif score > 2.6:
            truth = "hot"
        elif score > 1.3:
            truth = "warm"
        else:
            truth = "cold"
        hard = abs(score - 2.6) < 0.25 or abs(score - 1.3) < 0.25
        notes = {
            "hot": f"Asked for pricing on {g.pick(PRODUCTS)}; wants to start this quarter.",
            "warm": "Interested but timeline unclear; follow up after their planning cycle.",
            "cold": "Downloaded a guide, no reply to two follow-ups.",
            "disqualified": "Works at a competitor." if competitor else "Student project, no purchase intent.",
        }[truth]
        if g.r.random() < hard_ratio:
            notes = g.pick(["Mentioned budget but no timeline.", "Forwarded to a colleague.",
                            "Asked a technical question on the webinar.", ""])
        label, flipped = maybe_flip(g, truth, classes, noise)
        rid = f"lead-{i:06d}"
        out.append({
            "id": rid, "split": split_for(rid),
            "contact_name": p.name, "email": p.email, "phone": g.phone(), "title": p.title,
            "company": company, "industry": g.pick(INDUSTRIES), "employees": employees,
            "country": g.weighted({"US": 6, "CA": 1, "GB": 1.2, "DE": 0.8, "AU": 0.5}),
            "lead_source": source, "budget_confirmed": budget_confirmed,
            "is_decision_maker": decision_maker, "page_views_30d": page_views,
            "email_opens_30d": email_opens, "days_since_last_touch": days_since,
            "notes": notes, "label": label, "true_label": truth,
            "latent_score": round(score, 3), "near_boundary": hard,
            "label_noise_applied": flipped,
        })
    return out


# ---------------------------------------------------------------------------
# Bank statements
# ---------------------------------------------------------------------------

TXN_CATEGORIES = {
    # category: (merchants, amount range, sign, monthly frequency)
    "payroll_income": (["ACME EXAMPLE CO PAYROLL", "DIRECT DEP EMPLOYER"], (1800, 6500), +1, 2),
    "rent_mortgage": (["OAKVIEW PROPERTY MGMT", "HOMELOAN SERVICING"], (900, 3200), -1, 1),
    "groceries": (["FRESHMART #", "GREENLEAF GROCERS", "VALUE FOODS #"], (12, 220), -1, 7),
    "dining": (["CAFE LUMEN", "PIZZA HARBOR", "NOODLE BAR", "TACO STAND #"], (6, 95), -1, 8),
    "utilities": (["CITY WATER UTIL", "BRIGHT ENERGY CO", "FIBERNET ISP"], (35, 260), -1, 3),
    "subscriptions": (["STREAMFLIX", "MUSICBOX", "CLOUDDRIVE STORAGE", "GYMPASS"], (5, 60), -1, 3),
    "transport_fuel": (["QUICKFUEL #", "METRO TRANSIT", "RIDESHARE TRIP"], (3, 90), -1, 5),
    "shopping": (["MEGAMART ONLINE", "HOMEGOODS DEPOT", "BOOKNOOK"], (8, 400), -1, 4),
    "healthcare": (["CITY PHARMACY", "WELLNESS CLINIC"], (10, 350), -1, 1),
    "travel": (["SKYWAY AIR", "HARBOR HOTELS", "RENTACAR"], (80, 1400), -1, 0.4),
    "transfer": (["TRANSFER TO SAVINGS", "P2P PAYMENT TO", "TRANSFER FROM CHECKING"], (20, 1500), 0, 2),
    "fees_interest": (["MONTHLY SERVICE FEE", "ATM FEE", "INTEREST PAYMENT"], (0.5, 35), 0, 1),
    "cash_withdrawal": (["ATM WITHDRAWAL"], (20, 400), -1, 1.5),
}
BANKS = ["First Example Bank", "Riverbank Example Trust", "Copper Example Credit Union"]


def gen_statement(g: Gen, idx: int, hard_ratio: float, noise: float) -> dict:
    holder = g.person(company="n/a")
    start = date(2026, g.r.randint(1, 10), 1)
    end = (start.replace(day=28) + timedelta(days=4)).replace(day=1) - timedelta(days=1)
    opening = g.money(300, 12000)
    txns = []
    for cat, (merchants, (lo, hi), sign, freq) in TXN_CATEGORIES.items():
        count = int(freq) + (1 if g.r.random() < freq - int(freq) else 0)
        for _ in range(count):
            m = g.pick(merchants)
            if m.endswith("#"):
                m += str(g.r.randint(100, 999))
            elif m.endswith("TO"):
                m += f" {g.pick(FIRST).upper()} {g.pick(LAST)[0]}"
            s = sign or g.pick([-1, 1])
            if cat == "fees_interest":
                s = 1 if "INTEREST" in m else -1
            amt = g.money(lo, hi, log=True) * s
            txns.append({"date": g.date_between(start, end), "description": m,
                         "amount": round(amt, 2), "category": cat, "anomaly": None})
    # Injected anomalies, labeled.
    anomalies = []
    if g.r.random() < 0.5:
        src = g.pick([t for t in txns if t["amount"] < 0])
        dup = dict(src, anomaly="duplicate_charge")
        dup["date"] = min(end, src["date"] + timedelta(days=g.r.randint(0, 1)))
        txns.append(dup)
        anomalies.append("duplicate_charge")
    if g.r.random() < 0.3:
        txns.append({"date": g.date_between(start, end),
                     "description": f"INTL POS {g.pick(['LISBOA', 'OSAKA', 'NAIROBI', 'QUITO'])} {g.r.randint(1000, 9999)}",
                     "amount": -g.money(400, 4000), "category": "shopping", "anomaly": "unusual_foreign_charge"})
        anomalies.append("unusual_foreign_charge")
    if g.r.random() < 0.15:
        txns.append({"date": g.date_between(start, end), "description": "OVERDRAFT FEE",
                     "amount": -35.0, "category": "fees_interest", "anomaly": "overdraft"})
        anomalies.append("overdraft")
    if g.r.random() < hard_ratio:
        # Ambiguous descriptor: label is the truth, text is uninformative.
        txns.append({"date": g.date_between(start, end), "description": f"POS PURCHASE {g.r.randint(10000, 99999)}",
                     "amount": -g.money(5, 150), "category": g.pick(["groceries", "dining", "shopping"]),
                     "anomaly": None, "ambiguous_descriptor": True})
    txns.sort(key=lambda t: (t["date"], t["description"]))
    bal = opening
    cats = list(TXN_CATEGORIES)
    for j, t in enumerate(txns):
        bal = round(bal + t["amount"], 2)
        t["balance"] = bal
        t["id"] = f"stmt-{idx:05d}-t{j:03d}"
        t["label"], t["label_noise_applied"] = maybe_flip(g, t["category"], cats, noise)
        t["date"] = t["date"].isoformat()
    rid = f"stmt-{idx:05d}"
    return {
        "id": rid, "split": split_for(rid), "bank": g.pick(BANKS),
        "account_holder": holder.name, "address": g.address(),
        "account_number_masked": f"XXXX-XXXX-{g.r.randint(1000, 9999)}",
        "account_type": g.pick(["checking", "checking", "business checking"]),
        "period_start": start.isoformat(), "period_end": end.isoformat(),
        "opening_balance": opening, "closing_balance": bal,
        "total_credits": round(sum(t["amount"] for t in txns if t["amount"] > 0), 2),
        "total_debits": round(sum(t["amount"] for t in txns if t["amount"] < 0), 2),
        "statement_anomalies": anomalies, "transactions": txns,
    }


# ---------------------------------------------------------------------------
# Contracts
# ---------------------------------------------------------------------------

CONTRACT_TYPES = {
    "nda": "Mutual Non-Disclosure Agreement",
    "msa": "Master Services Agreement",
    "sow": "Statement of Work",
    "saas_subscription": "Software Subscription Agreement",
    "employment": "Employment Agreement",
    "commercial_lease": "Commercial Lease Agreement",
    "consulting": "Independent Consulting Agreement",
    "purchase_order_terms": "Purchase Agreement",
}
# Probability a clause appears per type (drives clause-presence labels).
CLAUSE_PROB = {
    "confidentiality":        {"nda": 1, "msa": .95, "sow": .3, "saas_subscription": .9, "employment": .9, "commercial_lease": .2, "consulting": .9, "purchase_order_terms": .5},
    "governing_law":          {k: .97 for k in CONTRACT_TYPES},
    "termination_for_convenience": {"nda": .4, "msa": .7, "sow": .5, "saas_subscription": .3, "employment": .8, "commercial_lease": .1, "consulting": .8, "purchase_order_terms": .3},
    "auto_renewal":           {"nda": .1, "msa": .5, "sow": .05, "saas_subscription": .85, "employment": 0, "commercial_lease": .4, "consulting": .2, "purchase_order_terms": .1},
    "limitation_of_liability": {"nda": .3, "msa": .95, "sow": .4, "saas_subscription": .95, "employment": .05, "commercial_lease": .5, "consulting": .7, "purchase_order_terms": .8},
    "indemnification":        {"nda": .2, "msa": .9, "sow": .3, "saas_subscription": .8, "employment": .1, "commercial_lease": .7, "consulting": .6, "purchase_order_terms": .7},
    "non_compete":            {"nda": .05, "msa": .05, "sow": 0, "saas_subscription": 0, "employment": .55, "commercial_lease": .05, "consulting": .25, "purchase_order_terms": 0},
    "payment_terms":          {"nda": 0, "msa": .9, "sow": .95, "saas_subscription": .95, "employment": .9, "commercial_lease": .95, "consulting": .95, "purchase_order_terms": .98},
    "ip_assignment":          {"nda": .05, "msa": .6, "sow": .6, "saas_subscription": .1, "employment": .9, "commercial_lease": 0, "consulting": .8, "purchase_order_terms": .1},
    "data_protection":        {"nda": .2, "msa": .6, "sow": .2, "saas_subscription": .9, "employment": .3, "commercial_lease": 0, "consulting": .3, "purchase_order_terms": .1},
}


def clause_text(g: Gen, clause: str, a: str, b: str, attrs: dict) -> str:
    if clause == "confidentiality":
        yrs = g.pick([2, 3, 5]); attrs["confidentiality_years"] = yrs
        return (f"Each party shall hold the other party's Confidential Information in strict confidence, use it solely "
                f"to perform under this Agreement, and not disclose it to any third party except to its employees and "
                f"advisors with a need to know. These obligations survive for {yrs} years after termination.")
    if clause == "governing_law":
        law = g.pick(STATES_LAW); attrs["governing_law"] = law
        return f"This Agreement is governed by the laws of {law}, without regard to its conflict-of-laws rules."
    if clause == "termination_for_convenience":
        days = g.pick([15, 30, 60, 90]); attrs["termination_notice_days"] = days
        return f"Either party may terminate this Agreement for any reason upon {days} days' prior written notice."
    if clause == "auto_renewal":
        m = g.pick([12, 24, 36]); attrs["renewal_term_months"] = m
        return (f"This Agreement automatically renews for successive {m}-month terms unless either party gives "
                f"written notice of non-renewal at least {g.pick([30, 60, 90])} days before the end of the then-current term.")
    if clause == "limitation_of_liability":
        cap = g.pick(["the fees paid in the twelve (12) months preceding the claim", "$1,000,000", "two times (2x) the annual fees"])
        attrs["liability_cap"] = cap
        return (f"Except for breaches of confidentiality or indemnification obligations, neither party's aggregate "
                f"liability shall exceed {cap}, and neither party is liable for indirect or consequential damages.")
    if clause == "indemnification":
        return (f"{a} shall defend, indemnify and hold harmless {b} from third-party claims arising from {a}'s "
                f"gross negligence, willful misconduct, or infringement of intellectual property rights.")
    if clause == "non_compete":
        mo = g.pick([6, 12, 18, 24]); attrs["non_compete_months"] = mo
        return (f"For {mo} months following termination, {b} shall not engage in a business that competes directly "
                f"with {a} within {g.pick(['the United States', 'a 50-mile radius', 'North America'])}.")
    if clause == "payment_terms":
        net = g.pick([15, 30, 45, 60]); attrs["payment_net_days"] = net
        fee = g.money(2000, 750000, log=True); attrs["contract_value"] = fee
        return (f"{b} shall pay {a} ${fee:,.2f} in accordance with the fee schedule. Invoices are payable within "
                f"{net} days of receipt; late amounts accrue interest at {g.pick([1, 1.5])}% per month.")
    if clause == "ip_assignment":
        return (f"All work product created by {a} in performing this Agreement is a work made for hire, and {a} "
                f"hereby assigns to {b} all right, title and interest therein.")
    if clause == "data_protection":
        return (f"Each party shall comply with applicable data protection laws and shall process Personal Data only "
                f"on documented instructions, implementing appropriate technical and organizational measures.")
    raise KeyError(clause)


HEADINGS = {c: c.replace("_", " ").title() for c in CLAUSE_PROB}
HEADINGS["termination_for_convenience"] = "Termination"
HEADINGS["ip_assignment"] = "Intellectual Property"


def gen_contracts(g: Gen, n: int, hard_ratio: float, noise: float) -> list[dict]:
    out = []
    types = list(CONTRACT_TYPES)
    for i in range(n):
        ctype = g.pick(types)
        a, b = g.company(), g.company()
        if ctype == "employment":
            b = g.person().name
        eff = g.date_between(date(2024, 1, 1), date(2026, 11, 1))
        attrs: dict = {"effective_date": eff.isoformat(), "party_a": a, "party_b": b}
        present = [c for c, p in CLAUSE_PROB.items() if g.r.random() < p[ctype]]
        hard = g.r.random() < hard_ratio
        title = CONTRACT_TYPES[ctype]
        if hard:
            # Generic title hides the type; classifier must use the body.
            title = g.pick(["Agreement", "Services and Terms", "Agreement Between the Parties"])
        g.r.shuffle(present)
        parts = [title.upper(), "",
                 f"This {title} (the \"Agreement\") is entered into as of {eff:%B %d, %Y} by and between "
                 f"{a} (\"{'Company' if ctype != 'commercial_lease' else 'Landlord'}\") and {b} "
                 f"(\"{ {'employment': 'Employee', 'commercial_lease': 'Tenant', 'consulting': 'Consultant'}.get(ctype, 'Counterparty') }\").", ""]
        purpose = {
            "nda": "The parties wish to explore a potential business relationship and may exchange confidential information.",
            "msa": "This Agreement sets the terms under which Company will provide services described in one or more Statements of Work.",
            "sow": f"This Statement of Work describes deliverables, milestones and fees for the {g.pick(PRODUCTS)} implementation project.",
            "saas_subscription": f"Company grants Counterparty a non-exclusive right to access {g.pick(PRODUCTS)} for {g.r.randint(5, 500)} named users.",
            "employment": f"Company agrees to employ Employee as {g.pick(['Software Engineer', 'Account Executive', 'Controller', 'Designer'])} on the terms below.",
            "commercial_lease": f"Landlord leases to Tenant approximately {g.r.randint(800, 20000):,} square feet at {g.address()}.",
            "consulting": "Consultant will provide advisory services as an independent contractor and not as an employee.",
            "purchase_order_terms": f"Seller agrees to sell and Buyer agrees to purchase {g.r.randint(10, 5000)} units of the goods listed in Exhibit A.",
        }[ctype]
        parts += ["1. Purpose", purpose, ""]
        for k, c in enumerate(present, start=2):
            parts += [f"{k}. {HEADINGS[c]}", clause_text(g, c, a, b, attrs), ""]
        parts += ["IN WITNESS WHEREOF, the parties have executed this Agreement as of the Effective Date.", "",
                  f"{a}: ____________________    {b}: ____________________"]
        label, flipped = maybe_flip(g, ctype, types, noise)
        rid = f"contract-{i:05d}"
        out.append({
            "id": rid, "split": split_for(rid), "title": title, "text": "\n".join(parts),
            "label": label, "true_label": ctype, "label_noise_applied": flipped, "hard_case": hard,
            "clauses": {c: (c in present) for c in CLAUSE_PROB}, "attributes": attrs,
        })
    return out


# ---------------------------------------------------------------------------
# Document images (optional; needs Pillow)
# ---------------------------------------------------------------------------

IMAGE_CLASSES = ["invoice", "receipt", "bank_statement", "contract_page", "email_printout",
                 "business_card", "purchase_order", "handwritten_note"]


def _font(size: int, mono: bool = False, bold: bool = False):
    from PIL import ImageFont
    cands = (["DejaVuSansMono.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
              "/System/Library/Fonts/Menlo.ttc", "/Library/Fonts/Courier New.ttf"] if mono else
             [("DejaVuSans-Bold.ttf" if bold else "DejaVuSans.ttf"),
              f"/usr/share/fonts/truetype/dejavu/DejaVuSans{'-Bold' if bold else ''}.ttf",
              f"/usr/share/fonts/truetype/liberation/LiberationSans-{'Bold' if bold else 'Regular'}.ttf",
              "/System/Library/Fonts/Helvetica.ttc", "/Library/Fonts/Arial.ttf"])
    for c in cands:
        try:
            return ImageFont.truetype(c, size)
        except OSError:
            continue
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def _wrap(text: str, width: int) -> list[str]:
    import textwrap
    out = []
    for para in text.split("\n"):
        out += textwrap.wrap(para, width) or [""]
    return out


def _page(w=850, h=1100):
    from PIL import Image, ImageDraw
    img = Image.new("RGB", (w, h), "white")
    return img, ImageDraw.Draw(img)


def render_document(g: Gen, cls: str, ctx: dict):
    """Draws a single page for `cls`. ctx may carry a statement/contract/email."""
    from PIL import Image, ImageDraw
    F, B, M = _font(16), _font(22, bold=True), _font(14, mono=True)
    if cls == "business_card":
        img = Image.new("RGB", (700, 400), g.pick(["white", "#f4f1ea", "#eef3f8"]))
        d = ImageDraw.Draw(img)
        p = g.person()
        d.text((40, 60), p.name, font=_font(34, bold=True), fill="black")
        d.text((40, 110), p.title, font=_font(20), fill="#444")
        d.text((40, 200), p.company, font=_font(22, bold=True), fill="#123")
        for k, line in enumerate([p.email, g.phone(), g.address()]):
            d.text((40, 250 + k * 32), line, font=F, fill="#333")
        return img
    if cls == "receipt":
        img, d = _page(420, 900)
        y = 30
        store = g.pick(["FRESHMART", "CAFE LUMEN", "QUICKFUEL", "BOOKNOOK", "HOMEGOODS DEPOT"])
        for line in [store.center(32), g.address()[:32], g.phone(), "-" * 32]:
            d.text((20, y), line, font=M, fill="black"); y += 22
        total = 0.0
        for _ in range(g.r.randint(3, 14)):
            amt = g.money(0.99, 39.99); total += amt
            d.text((20, y), f"{g.pick(['ITEM', 'COFFEE', 'BREAD', 'FUEL', 'BOOK', 'SNACK', 'SOAP']):<18}{amt:>12.2f}", font=M, fill="black"); y += 22
        tax = round(total * 0.07, 2)
        for line in ["-" * 32, f"{'SUBTOTAL':<18}{total:>12.2f}", f"{'TAX':<18}{tax:>12.2f}",
                     f"{'TOTAL':<18}{total + tax:>12.2f}", "", f"VISA ****{g.r.randint(1000, 9999)}",
                     g.date_between(date(2026, 1, 1), date(2026, 11, 28)).isoformat(), "THANK YOU"]:
            d.text((20, y), line, font=M, fill="black"); y += 22
        return img
    if cls == "handwritten_note":
        img = Image.new("RGB", (850, 650), g.pick(["#fffbe0", "#fff7c2", "white"]))
        d = ImageDraw.Draw(img)
        for yy in range(80, 650, 36):
            d.line([(0, yy), (850, yy)], fill="#cfe0f0")
        note = g.pick(["Call Jordan re: renewal before Fri", "Pick up toner + coffee",
                       "Q3 numbers -> send to finance", "Ask IT about VPN reset",
                       "Lunch w/ Priya Tue 12:30"])
        x, y = 50, 50
        for ch in note:
            d.text((x, y + g.r.randint(-3, 3)), ch, font=_font(g.r.randint(28, 34)), fill="#1a3a8a")
            x += g.r.randint(16, 22)
            if x > 780:
                x, y = 50, y + 72
        return img

    img, d = _page()
    y = 50

    def line(t, font=F, dy=24, fill="black", x=60):
        nonlocal y
        d.text((x, y), t, font=font, fill=fill); y += dy

    if cls in ("invoice", "purchase_order"):
        seller, buyer = g.company(), g.company()
        num = g.ref("INV" if cls == "invoice" else "PO")
        line(seller, B, 34)
        line(g.address()); line(g.phone(), dy=40)
        line("INVOICE" if cls == "invoice" else "PURCHASE ORDER", _font(30, bold=True), 50)
        line(f"{'Invoice' if cls == 'invoice' else 'PO'} #: {num}")
        line(f"Date: {g.date_between(date(2026, 1, 1), date(2026, 11, 28)):%Y-%m-%d}")
        line(("Bill To: " if cls == "invoice" else "Vendor: ") + buyer, dy=40)
        line(f"{'Description':<34}{'Qty':>5}{'Unit':>12}{'Amount':>12}", M, 26)
        sub = 0.0
        for _ in range(g.r.randint(2, 9)):
            q, u = g.r.randint(1, 40), g.money(5, 900); sub += q * u
            line(f"{g.pick(PRODUCTS + ['Consulting hours', 'Support plan', 'Hardware kit']):<34}{q:>5}{u:>12.2f}{q * u:>12.2f}", M, 24)
        y += 20
        line(f"{'Subtotal':>51}{sub:>12.2f}", M); line(f"{'Tax':>51}{sub * .08:>12.2f}", M)
        line(f"{'TOTAL':>51}{sub * 1.08:>12.2f}", M, 40)
        line(f"Terms: Net {g.pick([15, 30, 45])}" if cls == "invoice" else "Ship via: Ground. Authorized by: ________")
    elif cls == "bank_statement":
        s = ctx.get("statement") or gen_statement(g, 99999, 0, 0)
        line(s["bank"], B, 34)
        line(f"Account Statement  {s['period_start']} to {s['period_end']}", dy=30)
        line(f"{s['account_holder']}   Account {s['account_number_masked']}", dy=30)
        line(f"Opening balance: {s['opening_balance']:,.2f}   Closing balance: {s['closing_balance']:,.2f}", dy=40)
        line(f"{'Date':<12}{'Description':<34}{'Amount':>11}{'Balance':>12}", M, 26)
        for t in s["transactions"][:34]:
            line(f"{t['date']:<12}{t['description'][:33]:<34}{t['amount']:>11,.2f}{t['balance']:>12,.2f}", M, 22)
    elif cls == "contract_page":
        c = ctx.get("contract") or gen_contracts(g, 1, 0, 0)[0]
        lines = _wrap(c["text"], 82)
        line(lines[0], B, 40)
        for t in lines[1:40]:
            line(t, F, 23)
    elif cls == "email_printout":
        e = ctx.get("email") or gen_emails(g, 1, 0, 0)[0]
        for k in ("from", "to", "date", "subject"):
            line(f"{k.capitalize() + ':':<9} {e[k]}", F, 26)
        d.line([(60, y + 6), (790, y + 6)], fill="#999"); y += 24
        for t in _wrap(e["body"], 80)[:36]:
            line(t, F, 23)
    return img


def degrade(g: Gen, img, level: str):
    """Scan-like augmentations so image benchmarks aren't trivially clean."""
    from PIL import Image, ImageFilter
    if level == "clean":
        return img
    angle = g.r.uniform(-2.5, 2.5) if level == "scan" else g.r.uniform(-7, 7)
    img = img.rotate(angle, expand=True, fillcolor=(235, 235, 230))
    if g.r.random() < 0.6:
        img = img.filter(ImageFilter.GaussianBlur(g.r.uniform(0.3, 1.2 if level == "scan" else 2.0)))
    noise = Image.effect_noise(img.size, g.r.uniform(8, 30)).convert("RGB")
    img = Image.blend(img, noise, 0.06 if level == "scan" else 0.14)
    if level == "photo":
        tint = Image.new("RGB", img.size, (g.r.randint(200, 255), g.r.randint(190, 240), g.r.randint(160, 220)))
        img = Image.blend(img, tint, 0.18)
    return img


def gen_images(g: Gen, n: int, out: Path, hard_ratio: float, noise: float,
               emails: list, statements: list, contracts: list) -> list[dict]:
    out.mkdir(parents=True, exist_ok=True)
    rows = []
    for i in range(n):
        cls = IMAGE_CLASSES[i % len(IMAGE_CLASSES)] if g.r.random() < 0.8 else g.pick(IMAGE_CLASSES)
        ctx = {}
        if cls == "bank_statement" and statements:
            ctx["statement"] = g.pick(statements)
        if cls == "contract_page" and contracts:
            ctx["contract"] = g.pick(contracts)
        if cls == "email_printout" and emails:
            ctx["email"] = g.pick(emails)
        level = "clean"
        roll = g.r.random()
        if roll < hard_ratio:
            level = "photo"
        elif roll < hard_ratio + 0.4:
            level = "scan"
        img = degrade(g, render_document(g, cls, ctx), level)
        rid = f"img-{i:06d}"
        fmt = "jpg" if level != "clean" else "png"
        path = out / f"{rid}.{fmt}"
        if fmt == "jpg":
            img.save(path, quality=g.r.randint(55, 90))
        else:
            img.save(path, optimize=True)
        label, flipped = maybe_flip(g, cls, IMAGE_CLASSES, noise)
        rows.append({"id": rid, "split": split_for(rid), "file": f"images/{path.name}",
                     "label": label, "true_label": cls, "degradation": level,
                     "source_record": (ctx.get("statement") or ctx.get("contract") or ctx.get("email") or {}).get("id"),
                     "width": img.size[0], "height": img.size[1], "label_noise_applied": flipped})
    return rows


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

def write_jsonl(path: Path, rows: list[dict]):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False, default=str) + "\n")


def write_csv(path: Path, rows: list[dict]):
    import csv
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader(); w.writerows(rows)


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default="build/synthetic-data")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--emails", type=int, default=500)
    ap.add_argument("--leads", type=int, default=1000)
    ap.add_argument("--statements", type=int, default=60)
    ap.add_argument("--contracts", type=int, default=120)
    ap.add_argument("--images", type=int, default=240)
    ap.add_argument("--render-statements", action="store_true",
                    help="also write each statement as PNG + PDF (needs Pillow)")
    ap.add_argument("--hard-ratio", type=float, default=0.15,
                    help="fraction of ambiguous / distractor / degraded cases")
    ap.add_argument("--label-noise", type=float, default=0.0,
                    help="fraction of labels deliberately flipped (truth kept in true_* fields)")
    a = ap.parse_args(argv)

    # Fail before writing anything if rendering was requested but Pillow is
    # missing; a silent skip leaves a dataset with no images/ folder.
    if a.images or a.render_statements:
        try:
            import PIL  # noqa: F401
        except ImportError:
            sys.exit(f"error: Pillow is required for --images {a.images}"
                     f"{' and --render-statements' if a.render_statements else ''}.\n"
                     f"Install it with:  {sys.executable} -m pip install Pillow\n"
                     f"or pass --images 0 to build the text datasets only.")

    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    # Independent sub-seeds so changing one count doesn't reshuffle the others.
    sub = lambda name: Gen(int(hashlib.sha256(f"{a.seed}:{name}".encode()).hexdigest()[:12], 16))

    emails = gen_emails(sub("emails"), a.emails, a.hard_ratio, a.label_noise)
    write_jsonl(out / "emails/emails.jsonl", emails)

    leads = gen_leads(sub("leads"), a.leads, a.hard_ratio, a.label_noise)
    write_csv(out / "leads/leads.csv", leads)

    gs = sub("statements")
    statements = [gen_statement(gs, i, a.hard_ratio, a.label_noise) for i in range(a.statements)]
    write_jsonl(out / "bank_statements/statements.jsonl", statements)
    txn_rows = [{"statement_id": s["id"], "split": s["split"], **{k: v for k, v in t.items()}}
                for s in statements for t in s["transactions"]]
    write_csv(out / "bank_statements/transactions.csv",
              [{k: r.get(k) for k in ["id", "statement_id", "split", "date", "description", "amount",
                                      "balance", "label", "category", "anomaly", "label_noise_applied"]}
               for r in txn_rows])

    contracts = gen_contracts(sub("contracts"), a.contracts, a.hard_ratio, a.label_noise)
    write_jsonl(out / "contracts/contracts.jsonl", contracts)
    (out / "contracts/text").mkdir(parents=True, exist_ok=True)
    for c in contracts:
        (out / "contracts/text" / f"{c['id']}.txt").write_text(c["text"])

    images = []
    if a.images:
        images = gen_images(sub("images"), a.images, out / "images", a.hard_ratio, a.label_noise,
                            emails, statements, contracts)
        write_jsonl(out / "images/labels.jsonl", images)
    if a.render_statements:
        gr = sub("render")
        d = out / "bank_statements/rendered"
        d.mkdir(parents=True, exist_ok=True)
        for s in statements:
            img = render_document(gr, "bank_statement", {"statement": s})
            img.save(d / f"{s['id']}.png", optimize=True)
            img.save(d / f"{s['id']}.pdf", resolution=100)

    def dist(rows, key):
        return dict(sorted(Counter(r[key] for r in rows).items()))

    manifest = {
        "generator": "scripts/synthetic-data/generate.py", "generator_version": GENERATOR_VERSION,
        "seed": a.seed, "hard_ratio": a.hard_ratio, "label_noise": a.label_noise, "synthetic": True,
        "datasets": {
            "emails": {"file": "emails/emails.jsonl", "count": len(emails),
                       "task": "multiclass: labels.category (+ priority, sentiment, is_spam_or_phish, requires_reply)",
                       "class_distribution": Counter(e["labels"]["category"] for e in emails),
                       "sha256": sha(out / "emails/emails.jsonl")},
            "leads": {"file": "leads/leads.csv", "count": len(leads), "task": "multiclass: label",
                      "class_distribution": dist(leads, "label"), "sha256": sha(out / "leads/leads.csv")},
            "bank_statements": {"file": "bank_statements/statements.jsonl",
                                "transactions_file": "bank_statements/transactions.csv",
                                "count": len(statements), "transactions": len(txn_rows),
                                "task": "per-transaction category (label) + anomaly detection; statement-level extraction",
                                "class_distribution": dist(txn_rows, "label"),
                                "sha256": sha(out / "bank_statements/statements.jsonl")},
            "contracts": {"file": "contracts/contracts.jsonl", "count": len(contracts),
                          "task": "multiclass: label (contract type); multilabel: clauses; extraction: attributes",
                          "class_distribution": dist(contracts, "label"),
                          "sha256": sha(out / "contracts/contracts.jsonl")},
            "images": {"file": "images/labels.jsonl", "count": len(images),
                       "task": "document image classification: label",
                       "class_distribution": dist(images, "label") if images else {}},
        },
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2, default=dict))
    print(json.dumps({k: v["count"] for k, v in manifest["datasets"].items()}))
    print(f"wrote {out.resolve()}")
    if images:
        print(f"  images:    {(out / 'images').resolve()} ({len(images)} files + labels.jsonl)")
    if a.render_statements:
        print(f"  rendered:  {(out / 'bank_statements/rendered').resolve()}")
    print(f"  manifest:  {(out / 'manifest.json').resolve()}")


if __name__ == "__main__":
    main()
