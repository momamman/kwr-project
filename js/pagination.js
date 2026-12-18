/* Generic offset pagination for Supabase/PostgREST queries.
 *
 * Supabase/PostgREST caps an individual request at 1000 rows by default, so a
 * single .select('*') silently returns only the first page. This helper pages
 * until a short page is returned and returns every row plus the true count.
 *
 * It is deliberately free of app globals so it can be unit-tested in Node with
 * a mock client. In the browser it is exposed as window.fetchAllRows.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.fetchAllRows = factory();
})(typeof globalThis !== 'undefined' ? globalThis : this, function () {
  'use strict';

  const DEFAULT_PAGE_SIZE = 1000;
  const DEFAULT_MAX_ROWS = 50000;

  async function fetchAllRows(client, table, options) {
    const opts = options || {};
    const select = opts.select || '*';
    const orderColumn = opts.orderColumn || 'id';
    const ascending = opts.ascending !== false;
    const pageSize = Math.max(1, Math.min(Number(opts.pageSize) || DEFAULT_PAGE_SIZE, 1000));
    const maxRows = Number(opts.maxRows) || DEFAULT_MAX_ROWS;

    // Get the total first with a header-only request so row bodies are not
    // transferred twice. If the server cannot provide a count, paging still
    // returns every row; only the displayed total falls back to rows.length.
    let reportedCount = null;
    const countResult = await client.from(table)
      .select('id', { count: 'exact', head: true });
    if (!countResult.error) {
      reportedCount = typeof countResult.count === 'number' ? countResult.count : null;
    } else {
      console.warn(`Pagination: count failed for ${table}; paging without a total.`, countResult.error);
    }

    const rows = [];
    let from = 0;
    while (true) {
      const { data, error } = await client.from(table)
        .select(select)
        .order(orderColumn, { ascending })
        .range(from, from + pageSize - 1);
      if (error) throw error;

      const page = data || [];
      for (let i = 0; i < page.length; i += 1) rows.push(page[i]);

      if (page.length < pageSize) break;
      from += pageSize;

      if (rows.length >= maxRows) {
        throw new Error(
          `Refusing to truncate ${table}: more than ${maxRows} rows. ` +
          'Raise maxRows or paginate in the UI instead of returning a partial list.'
        );
      }
    }

    if (reportedCount !== null && reportedCount !== rows.length) {
      // The count was taken before paging and rows changed underneath us. The
      // pages are still complete as read, but the caller should know the total
      // moved rather than presenting a stale number as exact.
      console.warn(
        `Pagination: ${table} count is ${reportedCount} but ${rows.length} rows were read; ` +
        'the table may have changed while paging.'
      );
    }

    return { data: rows, count: rows.length, reportedCount: reportedCount };
  }

  fetchAllRows.DEFAULT_PAGE_SIZE = DEFAULT_PAGE_SIZE;
  fetchAllRows.DEFAULT_MAX_ROWS = DEFAULT_MAX_ROWS;

  return fetchAllRows;
});