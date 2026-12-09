'use strict';

const { toCents, formatCents } = require('./money');

function summarize(rows) {
  const byCategory = new Map();
  let total = 0;
  for (const row of rows) {
    const cents = toCents(row.amount);
    total += cents;
    byCategory.set(row.category, (byCategory.get(row.category) || 0) + cents);
  }
  return { total, byCategory };
}

function renderReport(rows) {
  const { total, byCategory } = summarize(rows);
  const lines = [...byCategory.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([category, cents]) => `${category}: ${formatCents(cents)}`);
  lines.push(`Total: ${formatCents(total)}`);
  return lines.join('\n');
}

module.exports = { summarize, renderReport };
