const { test, expect, waitLog } = require('./helpers');

test('start page shows the app, who is signed in and an empty list', async ({ page, api }) => {
  await page.goto('/');
  await expect(page.getByRole('heading', { name: '{{APP_NAME}}' })).toBeVisible();
  await expect(page.locator('#who')).toHaveText('Signed in as tester@example.com');
  await expect(page.locator('#list li')).toHaveCount(0);
  await expect(page.locator('#err')).toHaveText('');
});

test('adds an item, keeps it after a reload and deletes it', async ({ page, api }) => {
  await page.goto('/');
  await page.getByLabel('New item').fill('First <b>item</b>');
  await page.getByRole('button', { name: 'Add' }).click();
  // User text is shown as text, never as HTML.
  await expect(page.locator('#list li')).toHaveText(/First <b>item<\/b>/);
  await page.reload();
  await expect(page.locator('#list li')).toHaveCount(1);
  await page.getByRole('button', { name: /^Delete First/ }).click();
  await expect(page.locator('#list li')).toHaveCount(0);
  expect(await api.list()).toEqual([]);
});

test('shows the items that are already stored', async ({ page, api }) => {
  await api.add('One'); await api.add('Two');
  await page.goto('/');
  await expect(page.locator('#list li')).toHaveText([/One/, /Two/]);
});

test('reports a browser error to the logs without user data', async ({ page, api }) => {
  await page.goto('/');
  await page.evaluate(() => setTimeout(() => { throw new Error('boom from the test'); }));
  const hit = await waitLog((l) => l.source === 'client' && l.message === 'boom from the test');
  expect(hit.length).toBe(1);
  expect(hit[0].level).toBe('error');
});
