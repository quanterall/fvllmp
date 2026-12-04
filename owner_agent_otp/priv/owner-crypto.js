// The owner's key, in the owner's browser (docs/OWNER-KEY.md).
//
// The passphrase and the decrypted key never leave the browser: the node keeps
// only the key ENCRYPTED with the passphrase, in openssl's own format
// (PKCS#8, PBES2: PBKDF2-HMAC-SHA256 + AES-256-CBC), so that the owner's
// command-line tools (maintenance/owner.sh) read the same file. Signatures are
// ECDSA P-256 / SHA-256, DER-encoded and base64, as `openssl dgst -sign` makes
// them. Only the browser's own Web Crypto (crypto.subtle) is used.
//
//   FvllmpOwnerCrypto.newKey(passphrase)        -> {pem, pubPem, fingerprint}
//   FvllmpOwnerCrypto.loadKey(pem, passphrase)  -> a private CryptoKey (or throws)
//   FvllmpOwnerCrypto.sign(key, message)        -> base64 DER signature
//   FvllmpOwnerCrypto.fingerprint(pubPem)       -> SHA-256 hex of the public key
(function (root) {
  "use strict";
  // Browsers give their crypto only to secure pages (HTTPS, or localhost).
  const subtle = root.crypto && root.crypto.subtle;
  const needSecure = () => {
    if (!subtle) throw new Error("this page is not secure, so the browser gives it no crypto: open it over https://");
  };
  const ITER = 200000;

  // ── a little DER ─────────────────────────────────────────────────────────
  const OID = {
    pbes2: "1.2.840.113549.1.5.13", pbkdf2: "1.2.840.113549.1.5.12",
    hmacSHA256: "1.2.840.113549.2.9", aes256cbc: "2.16.840.1.101.3.4.1.42",
  };
  function len(n) {
    if (n < 128) return [n];
    const b = []; while (n > 0) { b.unshift(n & 255); n >>= 8; }
    return [0x80 | b.length, ...b];
  }
  function tlv(tag, bytes) { return Uint8Array.from([tag, ...len(bytes.length), ...bytes]); }
  function cat(...parts) { const out = []; for (const p of parts) out.push(...p); return Uint8Array.from(out); }
  const seq = (...p) => tlv(0x30, cat(...p));
  const octets = (b) => tlv(0x04, b);
  const nul = () => Uint8Array.from([0x05, 0x00]);
  function int(n) {
    const b = []; do { b.unshift(n & 255); n = Math.floor(n / 256); } while (n > 0);
    if (b[0] & 0x80) b.unshift(0);
    return tlv(0x02, b);
  }
  function oid(s) {
    const p = s.split(".").map(Number), b = [40 * p[0] + p[1]];
    for (const v of p.slice(2)) {
      const enc = [v & 127]; let x = v >> 7;
      while (x > 0) { enc.unshift(128 | (x & 127)); x >>= 7; }
      b.push(...enc);
    }
    return tlv(0x06, b);
  }
  // read(bytes, at) -> {tag, start, end, next}: one element.
  function read(b, at) {
    const tag = b[at]; let l = b[at + 1], start = at + 2;
    if (l & 0x80) { const n = l & 127; l = 0; for (let i = 0; i < n; i++) l = l * 256 + b[start + i]; start += n; }
    return { tag, start, end: start + l, next: start + l };
  }
  function children(b, el) {
    const out = []; let at = el.start;
    while (at < el.end) { const c = read(b, at); out.push(c); at = c.next; }
    return out;
  }
  function oidStr(b, el) {
    const v = b.slice(el.start, el.end), p = [Math.floor(v[0] / 40), v[0] % 40];
    let x = 0;
    for (const byte of v.slice(1)) { x = x * 128 + (byte & 127); if (!(byte & 128)) { p.push(x); x = 0; } }
    return p.join(".");
  }
  const bigInt = (b, el) => { let n = 0; for (let i = el.start; i < el.end; i++) n = n * 256 + b[i]; return n; };

  // ── PEM ──────────────────────────────────────────────────────────────────
  const b64 = (u8) => { let s = ""; for (const c of u8) s += String.fromCharCode(c); return root.btoa(s); };
  const unb64 = (s) => Uint8Array.from(root.atob(s), (c) => c.charCodeAt(0));
  function pem(label, der) {
    const s = b64(der).replace(/(.{64})/g, "$1\n").replace(/\n$/, "");
    return `-----BEGIN ${label}-----\n${s}\n-----END ${label}-----\n`;
  }
  function unpem(text, label) {
    const m = text.match(new RegExp(`-----BEGIN ${label}-----([\\s\\S]*?)-----END ${label}-----`));
    if (!m) throw new Error("not a " + label);
    return unb64(m[1].replace(/\s+/g, ""));
  }
  const hex = (buf) => Array.from(new Uint8Array(buf), (b) => b.toString(16).padStart(2, "0")).join("");

  async function aesKey(passphrase, salt, iter) {
    const base = await subtle.importKey("raw", new TextEncoder().encode(passphrase), "PBKDF2", false, ["deriveKey"]);
    return subtle.deriveKey({ name: "PBKDF2", salt, iterations: iter, hash: "SHA-256" },
                            base, { name: "AES-CBC", length: 256 }, false, ["encrypt", "decrypt"]);
  }

  // ── the owner key ────────────────────────────────────────────────────────
  async function newKey(passphrase) { needSecure();
    if (!passphrase || passphrase.length < 8) throw new Error("a passphrase of at least 8 characters");
    const kp = await subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
    const pkcs8 = new Uint8Array(await subtle.exportKey("pkcs8", kp.privateKey));
    const spki = new Uint8Array(await subtle.exportKey("spki", kp.publicKey));
    const salt = root.crypto.getRandomValues(new Uint8Array(16));
    const iv = root.crypto.getRandomValues(new Uint8Array(16));
    const enc = new Uint8Array(await subtle.encrypt({ name: "AES-CBC", iv }, await aesKey(passphrase, salt, ITER), pkcs8));
    const der = seq(
      seq(oid(OID.pbes2),
          seq(seq(oid(OID.pbkdf2), seq(octets(salt), int(ITER), seq(oid(OID.hmacSHA256), nul()))),
              seq(oid(OID.aes256cbc), octets(iv)))),
      octets(enc));
    return { pem: pem("ENCRYPTED PRIVATE KEY", der), pubPem: pem("PUBLIC KEY", spki),
             fingerprint: hex(await subtle.digest("SHA-256", spki)) };
  }

  async function loadKey(text, passphrase) { needSecure();
    const b = unpem(text, "ENCRYPTED PRIVATE KEY");
    const top = children(b, read(b, 0));                     // [algorithm, encrypted]
    const [algOid, params] = children(b, top[0]);
    if (oidStr(b, algOid) !== OID.pbes2) throw new Error("not a PBES2 key");
    const [kdf, cipher] = children(b, params);
    const [kdfOid, kdfParams] = children(b, kdf);
    if (oidStr(b, kdfOid) !== OID.pbkdf2) throw new Error("not PBKDF2");
    const kp = children(b, kdfParams);
    const salt = b.slice(kp[0].start, kp[0].end), iter = bigInt(b, kp[1]);
    const prf = kp.find((e) => e.tag === 0x30);
    if (prf && oidStr(b, children(b, prf)[0]) !== OID.hmacSHA256) throw new Error("the key's PBKDF2 is not HMAC-SHA256");
    const [cOid, ivEl] = children(b, cipher);
    if (oidStr(b, cOid) !== OID.aes256cbc) throw new Error("the key is not AES-256-CBC");
    const iv = b.slice(ivEl.start, ivEl.end), enc = b.slice(top[1].start, top[1].end);
    let pkcs8;
    try { pkcs8 = await subtle.decrypt({ name: "AES-CBC", iv }, await aesKey(passphrase, salt, iter), enc); }
    catch (e) { throw new Error("wrong passphrase"); }
    try { return await subtle.importKey("pkcs8", pkcs8, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]); }
    catch (e) { throw new Error("wrong passphrase"); }
  }

  // Web Crypto gives r||s; openssl wants DER SEQUENCE { INTEGER r, INTEGER s }.
  function derSig(raw) {
    const u = new Uint8Array(raw), half = u.length / 2;
    const i = (x) => { let s = 0; while (s < x.length - 1 && x[s] === 0) s++; x = x.slice(s); return tlv(0x02, x[0] & 0x80 ? [0, ...x] : x); };
    return seq(i(u.slice(0, half)), i(u.slice(half)));
  }
  async function sign(key, message) { needSecure();
    const raw = await subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(message));
    return b64(derSig(raw));
  }
  async function fingerprint(pubPem) { needSecure(); return hex(await subtle.digest("SHA-256", unpem(pubPem, "PUBLIC KEY"))); }

  root.FvllmpOwnerCrypto = { newKey, loadKey, sign, fingerprint };
})(typeof window !== "undefined" ? window : globalThis);
