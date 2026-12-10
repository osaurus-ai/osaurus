'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { toCents, formatCents } = require('../src/money');

test('parses amounts to whole cents', () => {
  assert.equal(toCents('7'), 700);
  assert.equal(toCents('0.5'), 50);
  assert.equal(toCents('1,250.00'), 125000);
  assert.equal(toCents('19.99'), 1999);
  assert.equal(toCents('-2.10'), -210);
});

test('rejects text that is not an amount', () => {
  assert.throws(() => toCents('abc'));
  assert.throws(() => toCents(''));
});

test('formats cents with thousands separators', () => {
  assert.equal(formatCents(138234), '$1,382.34');
  assert.equal(formatCents(-210), '-$2.10');
  assert.equal(formatCents(5), '$0.05');
});
