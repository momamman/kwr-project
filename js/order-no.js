/* Canonical order number for RPCs.
 *
 * The database stores the raw value ("0004", "INV-0004", "LEG-0007"); the UI
 * displays "#INV-0004"/"#LEG-0007". Invoice objects loaded from or saved to
 * the database carry both orderNo (raw) and invoiceNo (display). Never send
 * the display value to an RPC: the RPCs look orders up by the raw order_no.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.orderNoForRpc = factory();
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  function orderNoForRpc(inv) {
    if (!inv) return null;
    if (inv.orderNo) return inv.orderNo;
    const formatted = String(inv.invoiceNo || '');
    // Fallback for old/local objects that only have the display value: strip
    // the display "#", keeping "INV-####"/"LEG-####" for fixture/legacy rows.
    // New rows saved after this fix always carry orderNo, so this path is
    // only for pre-fix local data.
    return formatted.startsWith('#') ? formatted.slice(1) : formatted;
  }

  return orderNoForRpc;
});