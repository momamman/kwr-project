const test = require('node:test');
const assert = require('node:assert/strict');
const orderNoForRpc = require('../js/order-no.js');

test('prefers the raw database order_no', () => {
  assert.equal(orderNoForRpc({ invoiceNo: '#INV-0004', orderNo: 'INV-0004' }), 'INV-0004');
  assert.equal(orderNoForRpc({ invoiceNo: '#INV-0004', orderNo: '0004' }), '0004');
  assert.equal(orderNoForRpc({ invoiceNo: '#LEG-0007', orderNo: 'LEG-0007' }), 'LEG-0007');
});

test('falls back to stripping the display # for old local objects', () => {
  assert.equal(orderNoForRpc({ invoiceNo: '#INV-0004' }), 'INV-0004');
  assert.equal(orderNoForRpc({ invoiceNo: '#LEG-0007' }), 'LEG-0007');
  assert.equal(orderNoForRpc({ invoiceNo: 'INV-0004' }), 'INV-0004');
  assert.equal(orderNoForRpc({ invoiceNo: '0004' }), '0004');
});

test('returns null/empty for missing invoices', () => {
  assert.equal(orderNoForRpc(null), null);
  assert.equal(orderNoForRpc({}), '');
});