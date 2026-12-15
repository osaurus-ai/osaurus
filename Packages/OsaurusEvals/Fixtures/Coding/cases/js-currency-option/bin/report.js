#!/usr/bin/env node
'use strict';

const fs = require('fs');
const { parseCSV } = require('../src/csv');
const { renderReport } = require('../src/report');

function main(argv) {
  if (argv.length !== 1) {
    console.error('usage: report.js <file.csv>');
    return 2;
  }
  console.log(renderReport(parseCSV(fs.readFileSync(argv[0], 'utf8'))));
  return 0;
}

process.exitCode = main(process.argv.slice(2));
