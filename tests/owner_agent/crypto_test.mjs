// owner_agent_otp/priv/owner-crypto.js against openssl: what the owner's
// browser makes, openssl and maintenance/owner.sh read; and the other way.
//
//   node tests/owner_agent/crypto_test.mjs
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
eval(readFileSync(join(here, "../../owner_agent_otp/priv/owner-crypto.js"), "utf8"));
const OC = globalThis.FvllmpOwnerCrypto;
const T = mkdtempSync(join(tmpdir(), "ownercrypto-"));
let pass = 0, fail = 0;
const ok = (what, cond) => { console.log(`  ${cond ? "ok  " : "FAIL"} ${what}`); cond ? pass++ : fail++; };
const ossl = (args, input) => { try { return execFileSync("openssl", args, { input, stdio: ["pipe", "pipe", "pipe"] }).toString(); } catch (e) { return null; } };
const verify = (pubFile, msg, sigB64) => {
  writeFileSync(join(T, "sig.der"), Buffer.from(sigB64, "base64"));
  return ossl(["dgst", "-sha256", "-verify", pubFile, "-signature", join(T, "sig.der")], msg) !== null;
};

console.log("owner key made in the browser");
const k = await OC.newKey("correct horse battery");
writeFileSync(join(T, "b.pem"), k.pem); writeFileSync(join(T, "b.pub.pem"), k.pubPem);
ok("openssl reads it as an encrypted key", k.pem.startsWith("-----BEGIN ENCRYPTED PRIVATE KEY-----"));
const pub = ossl(["pkey", "-in", join(T, "b.pem"), "-passin", "pass:correct horse battery", "-pubout"]);
ok("openssl opens it with the passphrase, and finds the same public key", pub !== null && pub.trim() === k.pubPem.trim());
ok("openssl refuses it with a wrong passphrase", ossl(["pkey", "-in", join(T, "b.pem"), "-passin", "pass:wrong", "-pubout"]) === null);
const der = execFileSync("openssl", ["pkey", "-pubin", "-in", join(T, "b.pub.pem"), "-outform", "DER"]);
const sha = execFileSync("sha256sum", { input: der }).toString().split(" ")[0];
ok("its fingerprint is what owner.sh computes", sha === k.fingerprint && sha === await OC.fingerprint(k.pubPem));

const key = await OC.loadKey(k.pem, "correct horse battery");
const msg = "fvllmp-release|fvllmp-x|abc|def|9ec1|lab-a|2026-11-21T10:00:00Z";
ok("a browser signature verifies with openssl", verify(join(T, "b.pub.pem"), msg, await OC.sign(key, msg)));
ok("  ... and not for another message", !verify(join(T, "b.pub.pem"), msg + "x", await OC.sign(key, msg)));
let refused = false; try { await OC.loadKey(k.pem, "wrong passphrase"); } catch (e) { refused = /wrong passphrase/.test(e.message); }
ok("the browser refuses a wrong passphrase", refused);
let short = false; try { await OC.newKey("short"); } catch (e) { short = true; }
ok("the browser refuses a passphrase under 8 characters", short);

console.log("owner key made by openssl (maintenance/owner.sh init)");
execFileSync("openssl", ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-aes-256-cbc",
                         "-pass", "pass:pw-openssl-1", "-out", join(T, "o.pem")]);
execFileSync("openssl", ["pkey", "-in", join(T, "o.pem"), "-passin", "pass:pw-openssl-1", "-pubout", "-out", join(T, "o.pub.pem")]);
const okey = await OC.loadKey(readFileSync(join(T, "o.pem"), "utf8"), "pw-openssl-1");
ok("the browser opens openssl's key and signs; openssl verifies", verify(join(T, "o.pub.pem"), msg, await OC.sign(okey, msg)));
let n = 0; for (let i = 0; i < 40; i++) if (verify(join(T, "o.pub.pem"), msg + i, await OC.sign(okey, msg + i))) n++;
ok("40 signatures in a row verify (DER encoding of every r and s)", n === 40);

rmSync(T, { recursive: true, force: true });
console.log(`\nowner crypto: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
