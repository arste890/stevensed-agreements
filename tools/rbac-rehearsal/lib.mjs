// StevensED: helpers for the RBAC rehearsal against staging (run.mjs). Nothing here prints a secret.
import { createHmac } from 'node:crypto';
import { readFileSync, statSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { homedir } from 'node:os';

export const IDENTITY = 'https://auth-staging.stevensed.org';
export const AGREEMENTS = 'https://agreements-staging.stevensed.org';
const ALLOWED_HOSTS = new Set([new URL(IDENTITY).host, new URL(AGREEMENTS).host]);

// Staging only: refuse any other host, including production.
export function assertStaging(url) {
  const host = new URL(url).host;
  if (!ALLOWED_HOSTS.has(host)) throw new Error(`refused: ${host} is not a staging host`);
}

// T accounts: { "T1": { "email": "...", "password": "...", "totp": "<base32>" }, ... } in a 0600 file outside any repo.
export function loadAccounts(path = process.env.REHEARSAL_ACCOUNTS || `${homedir()}/.config/stevensed/staging-t-accounts.json`) {
  const mode = statSync(path).mode & 0o777;
  if (mode & 0o077) throw new Error(`refused: the accounts file must be 0600 (it is ${mode.toString(8)})`);
  const accounts = JSON.parse(readFileSync(path, 'utf8'));
  for (const key of ['T1', 'T2', 'T4']) {
    if (!accounts[key]?.email || !accounts[key]?.password) throw new Error(`the accounts file has no email or password for ${key}`);
  }
  if (!accounts.T3?.email) throw new Error('the accounts file has no email for T3');
  // T3 is disabled: identity refuses it before checking any password, so a placeholder is enough.
  accounts.T3.password ||= 'disabled-account-placeholder';
  return accounts;
}

function base32(text) {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  let bits = '';
  for (const ch of text.replace(/[\s=-]/g, '').toUpperCase()) {
    const v = alphabet.indexOf(ch);
    if (v < 0) throw new Error('the TOTP secret is not base32');
    bits += v.toString(2).padStart(5, '0');
  }
  return Buffer.from(bits.match(/.{8}/g).map((b) => parseInt(b, 2)));
}

// RFC 6238: SHA-1, 6 digits, 30-second steps.
export function totp(secret, at = Date.now()) {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(at / 1000 / 30)));
  const h = createHmac('sha1', base32(secret)).update(counter).digest();
  const o = h[h.length - 1] & 0xf;
  return String((h.readUInt32BE(o) & 0x7fffffff) % 1_000_000).padStart(6, '0');
}

// One Agreements user on staging, read-only: { exists, role, archived, managed } (no name or email is printed).
const SSH = ['-o', 'BatchMode=yes', '-i', process.env.REHEARSAL_SSH_KEY || `${homedir()}/.ssh/pangolin_oci`,
  process.env.REHEARSAL_SSH_HOST || 'ubuntu@137.131.47.0'];

export function agreementsUser(email) {
  const ruby = `
ActiveRecord::Base.transaction do
  ActiveRecord::Base.connection.execute('SET TRANSACTION READ ONLY')
  u = User.find_by(email: ${JSON.stringify(email.toLowerCase())})
  link = u && UserConfig.find_by(user: u, key: 'stevensed_sso')
  v = link && (JSON.parse(link.value) rescue link.value)
  puts({ exists: !u.nil?, role: u&.role, archived: !u&.archived_at.nil?, managed: v.is_a?(Hash) && v['managed'] == true,
         session_version: u&.stevensed_session_version }.to_json.prepend('REHEARSAL '))
  raise ActiveRecord::Rollback
end`;
  const out = execFileSync('ssh', [...SSH, 'sudo docker exec -i -w /app agreements-staging bin/rails runner -'],
    { input: ruby, encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'], timeout: 120_000 });
  const line = out.split('\n').find((l) => l.startsWith('REHEARSAL '));
  if (!line) throw new Error('no answer from Agreements staging');
  return JSON.parse(line.slice('REHEARSAL '.length));
}

// Report: one line per check, UTC time, pass or fail. Detail never carries a secret.
export class Report {
  constructor() { this.rows = []; }
  add(step, check, pass, detail = '') {
    const row = { at: new Date().toISOString().replace(/\.\d+Z$/, 'Z'), step, check, pass: !!pass, detail };
    this.rows.push(row);
    console.log(`${row.at}  ${row.pass ? 'PASS' : 'FAIL'}  ${step}: ${check}${detail ? ` (${detail})` : ''}`);
    return row.pass;
  }
  get passed() { return this.rows.length > 0 && this.rows.every((r) => r.pass); }
  markdown(title) {
    const lines = [`# ${title}`, '', `Run ${this.rows[0]?.at ?? ''} to ${this.rows.at(-1)?.at ?? ''}. Result: **${this.passed ? 'all passed' : 'failures'}**.`, '',
      '| UTC | Step | Check | Result | Detail |', '|---|---|---|---|---|'];
    for (const r of this.rows) lines.push(`| ${r.at} | ${r.step} | ${r.check} | ${r.pass ? 'pass' : '**fail**'} | ${r.detail} |`);
    return `${lines.join('\n')}\n`;
  }
}
