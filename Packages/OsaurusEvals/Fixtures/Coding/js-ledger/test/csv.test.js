'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { parseCSV } = require('../src/csv');

test('parses a header and rows', () => {
  assert.deepEqual(parseCSV('a,b\n1,2\n3,4\n'), [
    { a: '1', b: '2' },
    { a: '3', b: '4' },
  ]);
});

test('keeps commas inside quoted fields', () => {
  assert.deepEqual(parseCSV('payee,amount\n"Smith, Jones & Co","1,250.00"\n'), [
    { payee: 'Smith, Jones & Co', amount: '1,250.00' },
  ]);
});

test('reads a doubled quote as one quote', () => {
  assert.deepEqual(parseCSV('payee\n"The ""Good"" Printer"\n'), [{ payee: 'The "Good" Printer' }]);
});

test('accepts CRLF line endings and skips blank lines', () => {
  assert.deepEqual(parseCSV('a,b\r\n1,2\r\n\r\n'), [{ a: '1', b: '2' }]);
});
