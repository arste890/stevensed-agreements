// StevensED: end-to-end RBAC rehearsal for Agreements against staging (auth-staging and agreements-staging only).
// Steps 1 to 6 of the Agreements plan: sign-ins, a refusal, mover, joiner, back-channel logout, and leaver.
// Usage: see README.md. Writes a Markdown report; never prints a password, TOTP secret, or code.
import { createRequire } from 'node:module';
import { writeFileSync } from 'node:fs';
import { IDENTITY, AGREEMENTS, assertStaging, loadAccounts, totp, agreementsUser, Report } from './lib.mjs';

const require = createRequire(process.env.PLAYWRIGHT_FROM || import.meta.url);
const { chromium } = require('playwright');

const accounts = loadAccounts();
const report = new Report();
const lastStep = {};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const denverToday = () => new Date().toLocaleDateString('en-CA', { timeZone: 'America/Denver' });

// A fresh TOTP code, never one already used in this 30-second window (identity may refuse a reused code).
async function freshCode(key) {
  let step = Math.floor(Date.now() / 30000);
  if (lastStep[key] === step) { await sleep(30000 - (Date.now() % 30000) + 500); step = Math.floor(Date.now() / 30000); }
  lastStep[key] = step;
  if (!accounts[key].totp) throw new Error(`the accounts file has no TOTP secret for ${key}`);
  return totp(accounts[key].totp);
}

async function newContext(browser) {
  const context = await browser.newContext();
  const agreementsHost = new URL(AGREEMENTS).host;
  const access = accounts.access; // optional Cloudflare Access service token for agreements-staging
  // Every top-level navigation must stay on staging; Turnstile's own frames and scripts are allowed. Requests to
  // Agreements staging carry the Access service token, when one is set, and only there.
  await context.route('**/*', async (route) => {
    const req = route.request();
    let main = false;
    try { main = req.isNavigationRequest() && req.frame() === req.frame().page().mainFrame(); } catch { main = false; }
    if (main) {
      try { assertStaging(req.url()); } catch (e) { report.add('guard', 'navigation stayed on staging', false, new URL(req.url()).host); return route.abort(); }
    }
    if (access?.client_id && new URL(req.url()).host === agreementsHost) {
      return route.continue({ headers: { ...req.headers(), 'cf-access-client-id': access.client_id, 'cf-access-client-secret': access.client_secret } });
    }
    // Redirect hops are not routed, so identity's redirect back to the Agreements callback would go without the
    // token (and Access's own sign-in page is outside identity's form-action). So identity's redirects become a
    // page that moves on by script: each hop is then a new, routed navigation.
    if (main && access?.client_id) {
      const response = await route.fetch({ maxRedirects: 0 });
      const location = response.status() >= 300 && response.status() < 400 && response.headers().location;
      if (!location) return route.fulfill({ response });
      const next = new URL(location, req.url()).href;
      assertStaging(next);
      const headers = Object.fromEntries(response.headersArray().filter((h) => h.name.toLowerCase() === 'set-cookie').map((h) => [h.name, h.value]));
      return route.fulfill({ status: 200, contentType: 'text/html', headers, body: `<script>location.replace(${JSON.stringify(next)})</script>` });
    }
    return route.continue();
  });
  // A redirect can end somewhere else (for example an Access sign-in page): stop the run if the page leaves staging.
  context.on('page', (page) => page.on('framenavigated', (frame) => {
    if (frame !== page.mainFrame()) return;
    try { assertStaging(frame.url()); } catch { offStaging = new URL(frame.url()).host; }
  }));
  return context;
}

let offStaging = null;
function stopIfOffStaging() {
  if (offStaging) throw new Error(`a page left staging for ${offStaging}; for Cloudflare Access, add an "access" service token to the accounts file`);
}

// On the identity /login page: password, Turnstile (test keys pass by themselves), then the TOTP step if asked.
async function identityLogin(page, key) {
  const a = accounts[key];
  await page.locator('form[action="/login"] input[name=email]').fill(a.email);
  await page.locator('form[action="/login"] input[name=password]').fill(a.password);
  const widget = page.locator('.cf-turnstile');
  if (await widget.count()) await page.waitForFunction(() => document.querySelector('input[name="cf-turnstile-response"]')?.value, null, { timeout: 30000 });
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  // Wait for identity to move off /login (to /login/mfa, or back to the app) before deciding.
  await page.waitForURL((u) => u.host !== new URL(IDENTITY).host || u.pathname !== '/login', { timeout: 30000 }).catch(() => {});
  await page.waitForLoadState('networkidle').catch(() => {});
  if (new URL(page.url()).pathname === '/login/mfa') {
    await page.locator('form[action="/login/mfa"] input[name=code]').fill(await freshCode(key));
    await page.locator('form[action="/login/mfa"]').getByRole('button', { name: 'Verify' }).click();
    await page.waitForURL((u) => u.host !== new URL(IDENTITY).host || u.pathname !== '/login/mfa', { timeout: 30000 }).catch(() => {});
    await page.waitForLoadState('networkidle').catch(() => {});
  }
}

// Sign in to Agreements through identity. Returns where the browser ended up on Agreements.
async function signInAgreements(page, key) {
  // The sign-in page submits the StevensED form by itself; wait for it to leave /sign_in.
  await page.goto(`${AGREEMENTS}/sign_in`);
  await page.waitForURL((u) => u.host !== new URL(AGREEMENTS).host || u.pathname !== '/sign_in', { timeout: 30000 }).catch(() => {});
  if (new URL(page.url()).pathname === '/sign_in') await page.locator('#se-sso-form button').click({ timeout: 5000 }).catch(() => {});
  await page.waitForLoadState('domcontentloaded').catch(() => {});
  if (new URL(page.url()).host === new URL(IDENTITY).host) await identityLogin(page, key);
  await page.waitForLoadState('networkidle').catch(() => {});
  stopIfOffStaging();
  const url = new URL(page.url());
  return { onAgreements: url.host === new URL(AGREEMENTS).host, path: url.pathname };
}

async function signedInToAgreements(page) {
  const resp = await page.goto(`${AGREEMENTS}/settings/profile`);
  stopIfOffStaging();
  const url = new URL(page.url());
  return url.host === new URL(AGREEMENTS).host && url.pathname.startsWith('/settings') && resp?.ok();
}

// Wait for a pushed change to land in Agreements (pushes are immediate; the sweep may take a few minutes).
async function waitForUser(email, predicate, timeoutMs = 6 * 60_000) {
  const until = Date.now() + timeoutMs;
  let last;
  while (Date.now() < until) {
    last = agreementsUser(email);
    if (predicate(last)) return { ok: true, user: last };
    await sleep(15000);
  }
  return { ok: false, user: last };
}
const describe = (u) => (u?.exists ? `role ${u.role}${u.archived ? ', archived' : ''}${u.managed ? ', managed' : ''}` : 'no user');

// The identity console as T1: open T2's Roles and access tab, then run one dialog action (with the step-up if asked).
async function consoleOpenAccess(page, email) {
  await page.goto(`${IDENTITY}/admin/search?q=${encodeURIComponent(email)}`);
  const m = new URL(page.url()).pathname.match(/^\/admin\/users\/([^/]+)/);
  if (!m) throw new Error('the console search did not open exactly one user');
  await page.goto(`${IDENTITY}/admin/users/${m[1]}?tab=access`);
  return `${IDENTITY}/admin/users/${m[1]}?tab=access`;
}

async function consoleAction(page, accessUrl, act) {
  for (let attempt = 0; attempt < 2; attempt += 1) {
    await page.goto(accessUrl);
    await act(page);
    await page.waitForLoadState('networkidle').catch(() => {});
    if (new URL(page.url()).pathname !== '/admin/verify') return;
    await page.locator('form[action="/admin/verify"] input[name=code]').fill(await freshCode('T1'));
    await Promise.all([page.waitForLoadState('load'), page.locator('form[action="/admin/verify"]').getByRole('button', { name: 'Verify' }).click()]);
  }
  throw new Error('the console asked for multi-factor authentication twice');
}

const dialogForm = (page, action) => page.locator(`form[action$="/access"]:has(input[name=action][value="${action}"])`);

async function endRole(page, roleName, reason) {
  const row = page.locator('tr, li').filter({ hasText: roleName }).filter({ has: page.getByRole('button', { name: 'End', exact: true }) }).first();
  await row.getByRole('button', { name: 'End', exact: true }).click();
  const form = dialogForm(page, 'end').filter({ visible: true }).first();
  await form.locator('[name=reason]').fill(reason);
  await Promise.all([page.waitForLoadState('load'), form.getByRole('button', { name: 'End now' }).click()]);
}

async function assignRole(page, roleKey, reason) {
  await page.getByRole('button', { name: 'Assign a role' }).click();
  const form = dialogForm(page, 'assign').filter({ visible: true }).first();
  await form.locator('select[name=role]').selectOption(roleKey);
  await form.locator('[name=reason]').fill(reason);
  await Promise.all([page.waitForLoadState('load'), form.getByRole('button', { name: 'Assign', exact: true }).click()]);
}

// The "Roles in effect" line on a person's Roles and access tab, as text.
async function rolesInEffect(page) {
  const text = await page.locator('main').innerText();
  const m = text.match(/Roles in effect\s*\n([^\n]*)/);
  return m ? m[1].trim() : '';
}

async function markLeaver(page, email, reason) {
  await page.getByRole('button', { name: 'Mark as leaver' }).click();
  const form = dialogForm(page, 'leaver').filter({ visible: true }).first();
  await form.locator('input[name=last_day]').fill(denverToday());
  await form.locator('[name=reason]').fill(reason);
  await form.locator('input[name=confirm_text]').fill(email);
  await Promise.all([page.waitForLoadState('load'), form.getByRole('button', { name: 'End all roles' }).click()]);
}

const browser = await chromium.launch({ channel: process.env.REHEARSAL_CHANNEL || 'chrome', headless: process.env.REHEARSAL_HEADED !== '1' });
try {
  const t2Email = accounts.T2.email;

  // Step 1: sign-ins create managed users with the role from identity's entitlements.
  const pages = {};
  for (const [key, want] of [['T1', 'admin'], ['T2', 'editor'], ['T4', 'client']]) {
    pages[key] = await (await newContext(browser)).newPage();
    const where = await signInAgreements(pages[key], key);
    const u = agreementsUser(accounts[key].email);
    report.add('1 sign-in', `${key} signs in and is ${want}`, where.onAgreements && u.role === want && u.managed && !u.archived, `${describe(u)}; landed on ${where.path}`);
  }

  // Step 2: a disabled account gets no access.
  {
    const page = await (await newContext(browser)).newPage();
    await signInAgreements(page, 'T3');
    const inside = await signedInToAgreements(page);
    const u = agreementsUser(accounts.T3.email);
    report.add('2 refusal', 'T3 is refused and no Agreements user is created', !inside && !u.exists, describe(u));
  }

  // The console, as T1, in its own browser.
  const admin = await (await newContext(browser)).newPage();
  await admin.goto(`${IDENTITY}/login?return=${encodeURIComponent('/admin')}`);
  await identityLogin(admin, 'T1');
  const access = await consoleOpenAccess(admin, t2Email);

  // Step 3: mover. Ending Registrar leaves Bursar, so Agreements goes from editor to viewer.
  await consoleAction(admin, access, (p) => endRole(p, 'Registrar', 'Agreements RBAC rehearsal: mover'));
  {
    const r = await waitForUser(t2Email, (u) => u.role === 'viewer');
    report.add('3 mover', 'ending Registrar makes T2 a viewer', r.ok, describe(r.user));
  }

  // Step 4: joiner. Registrar again (prerequisites are already recorded), so editor again.
  await consoleAction(admin, access, (p) => assignRole(p, 'registrar', 'Agreements RBAC rehearsal: joiner'));
  {
    const r = await waitForUser(t2Email, (u) => u.role === 'editor');
    report.add('4 joiner', 'Registrar again makes T2 an editor', r.ok, describe(r.user));
  }

  // Step 5: back-channel logout. Signing out of identity ends T2's Agreements session.
  {
    // The role changes in steps 3 and 4 ended T2's Agreements session, so sign in again first.
    const page = pages.T2;
    await signInAgreements(page, 'T2');
    report.add('5 logout', 'T2 is signed in to Agreements before', await signedInToAgreements(page));
    const before = agreementsUser(t2Email).session_version ?? 0;
    await page.goto(`${IDENTITY}/logout`);
    const confirm = page.locator('form[action="/logout"]').getByRole('button', { name: 'Sign out' });
    if (await confirm.count()) await Promise.all([page.waitForLoadState('load'), confirm.click()]);
    const r = await waitForUser(t2Email, (u) => (u.session_version ?? 0) > before, 90_000);
    report.add('5 logout', 'identity sends a logout and Agreements ends the sessions', r.ok, `session version ${before} to ${r.user?.session_version}`);
    report.add('5 logout', 'the next Agreements page asks for sign-in', !(await signedInToAgreements(page)));
    const again = await signInAgreements(page, 'T2');
    report.add('5 logout', 'T2 signs in again', again.onAgreements && (await signedInToAgreements(page)));
  }

  // Step 6: leaver (last). All roles end; Agreements archives T2, ends its sessions, and refuses sign-in.
  {
    const before = agreementsUser(t2Email).session_version ?? 0;
    await consoleAction(admin, access, (p) => markLeaver(p, t2Email, 'Agreements RBAC rehearsal: leaver'));
    const r = await waitForUser(t2Email, (u) => u.archived);
    report.add('6 leaver', 'T2 is archived in Agreements', r.ok, describe(r.user));
    report.add('6 leaver', 'T2 sessions ended', (r.user?.session_version ?? 0) > before, `session version ${before} to ${r.user?.session_version}`);
    report.add('6 leaver', 'T2 no longer reaches Agreements', !(await signedInToAgreements(pages.T2)));
    const page = await (await newContext(browser)).newPage();
    await signInAgreements(page, 'T2');
    report.add('6 leaver', 'a new T2 sign-in is refused', !(await signedInToAgreements(page)));
  }
} catch (e) {
  report.add('run', 'completed without an error', false, String(e.message).slice(0, 200));
} finally {
  // REHEARSAL_RESET=1: put T2 back (active, Registrar and Bursar) so the next run needs nobody's help.
  // By default T2 stays a leaver. The console has no control for clearing the last day, so it stays recorded.
  if (process.env.REHEARSAL_RESET === '1') {
    try {
      const t2Email = accounts.T2.email;
      const admin = await (await newContext(browser)).newPage();
      await admin.goto(`${IDENTITY}/login?return=${encodeURIComponent('/admin')}`);
      await identityLogin(admin, 'T1');
      const access = await consoleOpenAccess(admin, t2Email);
      const reactivate = () => admin.locator('form:has(input[name=action][value=enable])').getByRole('button', { name: 'Reactivate' });
      if (await reactivate().count()) {
        await consoleAction(admin, access, async (p) => { await Promise.all([p.waitForLoadState('load'), reactivate().click()]); });
      }
      for (const [key, name] of [['registrar', 'Registrar'], ['bursar', 'Bursar']]) {
        await admin.goto(access);
        if (!(await rolesInEffect(admin)).includes(name)) await consoleAction(admin, access, (p) => assignRole(p, key, 'Agreements RBAC rehearsal: reset'));
      }
      await admin.goto(access);
      const inEffect = await rolesInEffect(admin);
      const active = !(await reactivate().count());
      report.add('reset', 'T2 is active with Registrar and Bursar in identity', active && inEffect.includes('Registrar') && inEffect.includes('Bursar'), `roles in effect: ${inEffect || 'none'}`);
      const r = await waitForUser(t2Email, (u) => !u.archived && u.role === 'editor');
      report.add('reset', 'provisioning restores T2 in Agreements as editor', r.ok, describe(r.user));
    } catch (e) {
      report.add('reset', 'completed without an error', false, String(e.message).slice(0, 200));
    }
  }
  await browser.close();
  const out = process.env.REHEARSAL_REPORT || 'rbac-rehearsal-report.md';
  writeFileSync(out, report.markdown('Agreements RBAC rehearsal on staging'));
  console.log(`report: ${out}`);
  process.exitCode = report.passed ? 0 : 1;
}
