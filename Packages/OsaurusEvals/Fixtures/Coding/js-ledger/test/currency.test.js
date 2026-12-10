'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { formatCents } = require('../src/money');
const { renderReport } = require('../src/report');

const root = path.join(__dirname, '..');

test('formats euros and pounds', () => {
  assert.equal(formatCents(123450, 'EUR'), '€1,234.50');
  assert.equal(formatCents(-5, 'GBP'), '-£0.05');
});

test('refuses an unknown currency', () => {
  assert.throws(() => formatCents(100, 'XYZ'));
});

test('renders a report in the chosen currency', () => {
  assert.equal(
    renderReport([{ category: 'Office', amount: '84.10' }], { currency: 'EUR' }),
    'Office: €84.10\nTotal: €84.10',
  );
});

test('the command line takes --currency in any case', () => {
  const out = execFileSync(
    process.execPath,
    [path.join(root, 'bin', 'report.js'), path.join(root, 'data', 'march.csv'), '--currency', 'gbp'],
    { encoding: 'utf8' },
  );
  assert.match(out, /^Total: £1,382\.34$/m);
});
