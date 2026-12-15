#!/usr/bin/env node
'use strict';

const fs = require('fs');
const { parseCSV } = require('../src/csv');
const { SYMBOLS } = require('../src/money');
const { renderReport } = require('../src/report');

function main(argv) {
  const args = [...argv];
  let currency = 'USD';
  const flag = args.indexOf('--currency');
  if (flag !== -1) {
    currency = String(args[flag + 1] || '').toUpperCase();
    args.splice(flag, 2);
  }
  if (args.length !== 1 || !SYMBOLS[currency]) {
    console.error(`usage: report.js <file.csv> [--currency ${Object.keys(SYMBOLS).join('|')}]`);
    return 2;
  }
  console.log(renderReport(parseCSV(fs.readFileSync(args[0], 'utf8')), { currency }));
  return 0;
}

process.exitCode = main(process.argv.slice(2));
