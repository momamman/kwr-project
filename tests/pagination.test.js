const test = require('node:test');
const assert = require('node:assert/strict');
const fetchAllRows = require('../js/pagination.js');

// Minimal supabase-js client: header-only count + range queries.
function makeClient(rows, options) {
  const opts = options || {};
  const failOnDataPage = opts.failOnDataPage || 0;
  let dataPage = 0;
  let countCalls = 0;

  const client = {
    from(table) {
      const query = {
        select(columns, selectOptions) {
          if (selectOptions && selectOptions.head) {
            countCalls += 1;
            return Promise.resolve({ data: [], count: rows.length, error: null });
          }
          query._columns = columns;
          return query;
        },
        order(column, orderOptions) {
          query._order = column;
          query._ascending = orderOptions ? orderOptions.ascending : true;
          return query;
        },
        range(from, to) {
          dataPage += 1;
          if (dataPage === failOnDataPage) {
            return Promise.resolve({ data: null, error: new Error('simulated page failure') });
          }
          return Promise.resolve({ data: rows.slice(from, to + 1), error: null });
        }
      };
      return query;
    },
    stats: () => ({ dataPage, countCalls })
  };
  return client;
}

test('pages through 2500 rows with 1000-row requests', async () => {
  const rows = Array.from({ length: 2500 }, (_, i) => ({ id: `id-${i}`, n: i }));
  const client = makeClient(rows);

  const result = await fetchAllRows(client, 'orders', { select: '*', orderColumn: 'id' });

  assert.equal(result.data.length, 2500);
  assert.equal(result.count, 2500);
  assert.equal(result.reportedCount, 2500);
  assert.deepEqual(result.data[0], { id: 'id-0', n: 0 });
  assert.deepEqual(result.data[2499], { id: 'id-2499', n: 2499 });
  assert.equal(client.stats().dataPage, 3); // 1000 + 1000 + 500
});

test('handles an empty table', async () => {
  const result = await fetchAllRows(makeClient([]), 'customers', { select: '*', orderColumn: 'id' });
  assert.deepEqual(result.data, []);
  assert.equal(result.count, 0);
  assert.equal(result.reportedCount, 0);
});

test('handles an exact multiple of the page size', async () => {
  const rows = Array.from({ length: 1000 }, (_, i) => ({ id: `id-${i}` }));
  const client = makeClient(rows);
  const result = await fetchAllRows(client, 'orders', { select: '*', orderColumn: 'id' });
  assert.equal(result.data.length, 1000);
  assert.equal(result.count, 1000);
  assert.equal(client.stats().dataPage, 2); // 1000 + empty
});

test('propagates a page error instead of returning a partial list', async () => {
  const rows = Array.from({ length: 2500 }, (_, i) => ({ id: `id-${i}` }));
  await assert.rejects(
    fetchAllRows(makeClient(rows, { failOnDataPage: 2 }), 'orders', { select: '*', orderColumn: 'id' }),
    /simulated page failure/
  );
});

test('refuses to truncate silently when maxRows is exceeded', async () => {
  const rows = Array.from({ length: 2500 }, (_, i) => ({ id: `id-${i}` }));
  await assert.rejects(
    fetchAllRows(makeClient(rows), 'orders', { select: '*', orderColumn: 'id', maxRows: 1500 }),
    /Refusing to truncate/
  );
});

test('reports a count mismatch instead of hiding it', async () => {
  const rows = Array.from({ length: 2500 }, (_, i) => ({ id: `id-${i}` }));
  const client = makeClient(rows);
  const originalFrom = client.from;
  client.from = function (table) {
    const query = originalFrom.call(client, table);
    const select = query.select;
    query.select = function (columns, selectOptions) {
      if (selectOptions && selectOptions.head) {
        return Promise.resolve({ data: [], count: 100, error: null });
      }
      return select.apply(this, arguments);
    };
    return query;
  };

  const result = await fetchAllRows(client, 'orders', { select: '*', orderColumn: 'id' });
  assert.equal(result.data.length, 2500);
  assert.equal(result.count, 2500);
  assert.equal(result.reportedCount, 100);
});