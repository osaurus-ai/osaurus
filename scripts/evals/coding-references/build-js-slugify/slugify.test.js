'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const slugify = require('./slugify');

test('lowercases and joins words with dashes', () => {
  assert.equal(slugify('Hello, World!'), 'hello-world');
});

test('drops accents', () => {
  assert.equal(slugify('Crème Brûlée'), 'creme-brulee');
});

test('never leaves leading, trailing or doubled dashes', () => {
  assert.equal(slugify('  -- Big   news --  '), 'big-news');
});

test('turns empty text into an empty slug', () => {
  assert.equal(slugify(''), '');
});
