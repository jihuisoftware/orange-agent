import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import {join} from 'node:path';

const fixture = JSON.parse(readFileSync(0, 'utf8'));
const origin = new URL(fixture.origin);
assert.equal(origin.hostname, '127.0.0.1');
assert.equal(origin.protocol, 'http:');
const {chromium} = createRequire(join(fixture.web, 'apps/web/package.json'))('@playwright/test');
const browser = await chromium.launch({channel: 'chrome', headless: true});
try {
  const page = await browser.newPage({viewport: {width: 360, height: 760}, colorScheme: 'dark'});
  const requests = new Set();
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    requests.add(url.href);
    if (url.origin !== origin.origin) return route.abort();
    return route.continue();
  });
  const response = await page.goto(new URL('/operations', origin).href);
  assert.equal(response.status(), 200);
  assert.equal(await page.getByRole('heading', {name:'Platform operations'}).count(), 1);
  const rows = page.locator('tbody tr');
  assert.equal(await rows.count(), fixture.metrics.length);
  for (const [index, metric] of fixture.metrics.entries()) {
    const row = rows.nth(index);
    assert.equal(await row.getByRole('rowheader').innerText(), metric.title);
    const cells = await row.getByRole('cell').allInnerTexts();
    assert.equal(cells[1], metric.unit);
    if (metric.unit === 'seconds' && metric.value !== null) {
      assert.match(cells[0], /^\d+$/);
      assert.ok(Number(cells[0]) >= metric.value);
    } else {
      assert.equal(cells[0], metric.value === null ? 'No pending items' : String(metric.value));
    }
  }
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await Promise.all([
    page.waitForNavigation(),
    page.getByRole('link', {name:'Refresh snapshot'}).click(),
  ]);
  assert.equal(await rows.count(), fixture.metrics.length);
  assert.deepEqual([...requests].sort(), ['/operations','/operations/style.css'].map(path => new URL(path, origin).href).sort());
  console.log(JSON.stringify({dashboard_rows: fixture.metrics.length, local_resources: requests.size, refreshed: true}));
} finally {
  await browser.close();
}
