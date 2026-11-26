// Incident Expedia des 25 et 26/11/2026 : la page « /Account/Logon » passait pour une page interne (sonde
// « vivante » devant l'écran de connexion), et un seul « pas d'étape mot de passe » fermait le site jusqu'au
// lendemain. Chrome de test headless (port et profil dédiés) + page locale ; aucun secret.
import fs from "node:fs"; import os from "node:os"; import path from "node:path"; import http from "node:http";
import assert from "node:assert/strict";

const HOME = fs.mkdtempSync(path.join(os.tmpdir(), "sesame-expedia-"));
process.env.SESAME_HOME = HOME;
process.env.SESAME_KEYCHAIN_SERVICE = "sesame-expedia-" + process.pid;
process.env.SESAME_CDP_URL = "http://127.0.0.1:9246";
process.env.SESAME_CHROME_HEADLESS = "1";
delete process.env.SESAME_NO_LOCK;
setTimeout(() => { console.error("⏱ délai global dépassé"); process.exit(2); }, 120000).unref();

const PORT = 8856, base = `http://127.0.0.1:${PORT}`;
const srv = http.createServer((q, r) => {
  const u = q.url.split("?")[0];
  if (u === "/favicon.ico") { r.writeHead(404); return r.end(); }
  r.setHeader("content-type", "text/html; charset=utf-8");
  // Écran d'accueil d'Expedia : aucun champ, un lien « Se connecter », aucune déconnexion.
  if (u === "/Account/Logon") return r.end('<h1>Bienvenue dans Partner Central</h1><a href="/partner/login">Se connecter</a>');
  if (u === "/ancien") { r.writeHead(302, { location: "/Account/Logon?returnUrl=%2Fancien" }); return r.end(); }
  if (u === "/supply/home") return r.end("<h1>Accueil</h1><p>Vos performances</p>");
  r.end("<p>accueil</p>");
});
await new Promise(r => srv.listen(PORT, "127.0.0.1", r));

const cfg = await import("../src/config.js");
const { connect, openPage, looksSignedIn, probeSession, sessionSettings, stopLaunchedChrome } = await import("../src/browser.js");
const state = await import("../src/state.js");
const site = (extra = {}) => ({ key: "demo", domain: "127.0.0.1", loginUrl: `${base}/`, policy: "always", selectors: {}, ...extra });

let failed = null;
try {
  {
    const s = sessionSettings({ domain: "expediapartnercentral.com" });
    assert.match(s.probeUrl, /\/lodging\/bookings$/);
    const dead = new RegExp(s.deadUrlRe, "i");
    assert.ok(dead.test("https://www.expediapartnercentral.com/Account/Logon?returnUrl=x"));
    assert.ok(dead.test("https://accounts.expediagroup.com/partner/login"));
    assert.ok(!dead.test("https://apps.expediapartnercentral.com/lodging/bookings?htid=1"));
    assert.ok(!dead.test("https://apps.expediapartnercentral.com/supply/home"));
    assert.equal(sessionSettings({ domain: "expediapartnercentral.com", session: { probeUrl: "https://x.test/p" } }).probeUrl, "https://x.test/p");
    assert.deepEqual(sessionSettings({ domain: "exemple.test" }), {});
    console.log("  1 réglages de sonde d'Expedia livrés avec le code, remplaçables par site");
  }
  {
    cfg.saveSites({ demo: site() });
    const b = await connect();
    const page = await openPage(b, `${base}/Account/Logon`);
    assert.equal(await looksSignedIn(page, site()), false, "/Account/Logon n'est pas une session ouverte");
    const p = await probeSession(b, site({ loginUrl: `${base}/Account/Logon` }));
    assert.notEqual(p.state, "alive", `sonde devant la page de connexion : ${p.state} (${p.reason})`);
    // Demi-session : l'onglet est sur un écran récent, la page ancienne renvoie à la connexion.
    await page.goto(`${base}/supply/home`);
    const q = await probeSession(b, site({ session: { probeUrl: `${base}/ancien`, deadUrlRe: "/Account/Logon" } }));
    assert.equal(q.state, "dead", `demi-session : ${q.state} (${q.reason})`);
    await b.close();
    console.log("  2 page « Logon » et demi-session : la sonde ne dit plus « vivante »");
  }
  {
    const one = { domain: "expediapartnercentral.com" };
    const fail = code => state.recordOutcome("exp", { ok: false, outcome: "fail", code }, one);
    fail("fail.no_password_step"); fail("fail.no_password_step");
    assert.equal(state.checkLock("exp").locked, false, "deux « pas d'étape mot de passe » ne verrouillent pas");
    fail("fail.no_password_step");
    assert.equal(state.checkLock("exp").locked, true, "le troisième du jour verrouille");
    state.recordOutcome("exp2", { ok: false, outcome: "fail", code: "fail.password_rejected" }, one);
    assert.equal(state.checkLock("exp2").locked, true, "un mot de passe refusé verrouille toujours au premier");
    console.log("  3 verrou : « pas d'étape mot de passe » au 3e essai du jour, mot de passe refusé au 1er");
  }
} catch (e) {
  failed = e;
} finally {
  await stopLaunchedChrome();
  srv.closeAllConnections?.(); srv.close();
  await new Promise(r => setTimeout(r, 1200));
  fs.rmSync(HOME, { recursive: true, force: true });
}
if (failed) { console.error("❌ expedia :", failed.message); process.exit(1); }
console.log("✅ expedia OK");
