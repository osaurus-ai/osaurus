'use strict';

const SYMBOLS = { USD: '$', EUR: '€', GBP: '£' };

// "1,250.00" -> 125000.
function toCents(text) {
  const value = parseFloat(String(text).trim().replace(/,/g, ''));
  if (Number.isNaN(value)) {
    throw new Error(`not an amount: ${text}`);
  }
  return Math.floor(value * 100);
}

function formatCents(cents, currency = 'USD') {
  const symbol = SYMBOLS[currency];
  if (!symbol) throw new Error(`unknown currency: ${currency}`);
  const sign = cents < 0 ? '-' : '';
  const abs = Math.abs(cents);
  const whole = String(Math.floor(abs / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  return `${sign}${symbol}${whole}.${String(abs % 100).padStart(2, '0')}`;
}

module.exports = { toCents, formatCents, SYMBOLS };
