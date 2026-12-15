'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { renderReport } = require('../src/report');

test('totals by category and overall', () => {
  const rows = [
    { category: 'Meals', amount: '19.99' },
    { category: 'Travel', amount: '-2.10' },
    { category: 'Meals', amount: '12.35' },
  ];
  assert.equal(renderReport(rows), 'Meals: $32.34\nTravel: -$2.10\nTotal: $30.24');
});
