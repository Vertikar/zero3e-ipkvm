// Logs in to the KVM web interface with a real browser.
// Usage: KVM_PASSWORD=... node tests/web-test.js <url> <screenshot directory>
const assert = require("node:assert");
const { chromium } = require("playwright");

const [url, outDir] = process.argv.slice(2);
const TIMEOUT = 120000; // The emulated board is slow.

async function login(page, password) {
  await page.fill("#user-input", "admin");
  await page.fill("#passwd-input", password);
  const [response] = await Promise.all([
    page.waitForResponse((r) => r.url().includes("/api/auth/login")),
    page.click("#login-button"),
  ]);
  return response.status();
}

async function main() {
  const browser = await chromium.launch();
  const context = await browser.newContext({
    ignoreHTTPSErrors: true, // Every board has its own self-signed certificate.
    viewport: { width: 1280, height: 800 },
  });
  context.setDefaultTimeout(TIMEOUT);

  let page = await context.newPage();
  await page.goto(`${url}/kvm/`);
  assert.match(page.url(), /\/login/);
  console.log("ok: the KVM page asks for a login");

  assert.strictEqual(await login(page, "admin"), 403);
  console.log("ok: admin/admin is refused");

  page = await context.newPage();
  await page.goto(`${url}/login/`);
  assert.strictEqual(await login(page, process.env.KVM_PASSWORD), 200);
  console.log("ok: the generated password works");

  await page.goto(`${url}/`);
  await page.locator("#apps-box a").first().waitFor();
  await page.screenshot({ path: `${outDir}/home.png` });
  console.log("ok: the home page lists its apps");

  await page.goto(`${url}/kvm/`);
  await page.locator("#link-led.led-green").waitFor();
  // An open KVM page starts the video and OCR parts of kvmd, so look again.
  await page.waitForTimeout(10000);
  assert.strictEqual(await page.locator("#link-led").getAttribute("class"), "led-green");
  await page.screenshot({ path: `${outDir}/kvm.png` });
  console.log("ok: the KVM page stays connected to kvmd");

  await browser.close();
}

main().catch((error) => {
  console.error("FAIL:", error);
  process.exit(1);
});
