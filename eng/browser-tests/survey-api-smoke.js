'use strict';

const assert = require('node:assert/strict');
const { chromium } = require('playwright');

async function main() {
    const url = new URL(process.argv[2]);
    assert.equal(url.protocol, 'http:', 'The browser smoke requires a local HTTP site');
    assert.equal(url.hostname, 'localhost', 'The browser smoke only permits localhost');
    assert.equal(url.pathname, '/', 'The browser smoke must start at the site root');
    assert.equal(url.search, '', 'The browser smoke does not accept a query string');
    assert.equal(url.hash, '', 'The browser smoke does not accept a fragment');
    const origin = url.origin;
    const failures = [];
    const responses = [];
    const blockedHosts = new Set();
    const browser = await chromium.launch({ channel: 'msedge', headless: true });
    try {
        const context = await browser.newContext({ serviceWorkers: 'block' });
        await context.route('**/*', async route => {
            const requestUrl = new URL(route.request().url());
            if (requestUrl.origin !== origin) {
                blockedHosts.add(requestUrl.hostname);
                await route.abort();
            } else {
                await route.continue();
            }
        });
        await context.routeWebSocket('**/*', socket => socket.close());
        const page = await context.newPage();
        page.on('pageerror', error => failures.push(`JavaScript error: ${error.message}`));
        page.on('requestfailed', request => {
            if (new URL(request.url()).origin === origin) {
                failures.push(`Local request failed: ${new URL(request.url()).pathname}`);
            }
        });
        page.on('response', response => {
            const responseUrl = new URL(response.url());
            if (responseUrl.origin !== origin) return;
            if (response.status() >= 400) failures.push(`Local HTTP ${response.status()}: ${responseUrl.pathname}`);
            responses.push(responseUrl.pathname.toLowerCase());
        });

        const home = await page.goto(origin, { waitUntil: 'networkidle' });
        assert.equal(home.status(), 200, 'Home page must return HTTP 200');
        assert.equal(await page.locator('h1').first().textContent(), 'ASP.NET');
        assert.ok(responses.some(path => path.includes('jquery')), 'The home page must load jQuery');
        assert.ok(responses.some(path => path.includes('bootstrap')), 'The home page must load Bootstrap');

        const libraries = await page.evaluate(() => ({
            jquery: typeof window.jQuery === 'function',
            modal: typeof window.jQuery?.fn.modal === 'function'
        }));
        assert.ok(libraries.jquery && libraries.modal, 'jQuery and the Bootstrap modal plugin must execute');
        await page.addScriptTag({ url: `${origin}/Scripts/jquery.validate.js` });
        const validation = await page.evaluate(() => {
            const form = window.jQuery('<form><input name="smoke" required></form>').appendTo('body');
            form.validate({ ignore: [] });
            const empty = form.valid();
            form.find('input').val('synthetic');
            const filled = form.valid();
            form.remove();
            return { empty, filled };
        });
        assert.deepEqual(validation, { empty: false, filled: true }, 'The validation required rule must reject empty input and accept a value');
        assert.deepEqual(failures, [], 'Local requests and page JavaScript must succeed');
        console.log('PASS: home page renders and loads jQuery and Bootstrap');
        console.log('PASS: explicitly loaded jQuery Validation rejects empty input and accepts a value');
        console.log(`PASS: external browser requests blocked (${blockedHosts.size} host(s)); telemetry not tested`);
        await context.close();
    } finally {
        await browser.close();
    }
}

main().catch(error => {
    console.error(error.stack || error.message);
    process.exitCode = 1;
});
