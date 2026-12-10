'use strict';

// "1,250.00" -> 125000. Read from the digits, never through a float.
function toCents(text) {
  const match = /^(-)?(\d*)(?:\.(\d{0,2}))?$/.exec(String(text).trim().replace(/,/g, ''));
  if (!match || (match[2] === '' && !match[3])) {
    throw new Error(`not an amount: ${text}`);
  }
  const cents = Number(match[2] || '0') * 100 + Number((match[3] || '').padEnd(2, '0'));
  return match[1] ? -cents : cents;
}

function formatCents(cents) {
  const sign = cents < 0 ? '-' : '';
  const abs = Math.abs(cents);
  const whole = String(Math.floor(abs / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  return `${sign}$${whole}.${String(abs % 100).padStart(2, '0')}`;
}

module.exports = { toCents, formatCents };
