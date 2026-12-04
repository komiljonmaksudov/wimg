#!/usr/bin/env bun
// Answers TestFlight's "Missing Compliance" for a new build: waits until App
// Store Connect has processed it, then attaches the export compliance answer
// already given for an earlier build (an approved app encryption declaration).
//
//   bun scripts/asc-encryption.ts <build number>     (CFBundleVersion, CI: the Unix time)
//
// Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_CONTENT (the .p8 text).
//
// Why not Info.plist: the honest answer is "uses standard encryption not
// provided by iOS" (sync: XChaCha20-Poly1305), and ITSAppUsesNonExemptEncryption
// = true then demands an export compliance code wimg doesn't have (v1.0.0
// upload failed). The answer in App Store Connect ("standard algorithms", not
// in France) creates a declaration; this script reuses the newest approved one
// that matches it. Changes nothing when none matches (prints what it found).

import { createSign } from "node:crypto";

const BUNDLE_ID = "com.wimg.app";
const API = "https://api.appstoreconnect.apple.com";
const POLL_S = 30;
const WAIT_MIN = 45;

const buildNumber = process.argv[2];
if (!buildNumber) throw new Error("usage: bun scripts/asc-encryption.ts <build number>");
const env = (k: string) => {
  const v = process.env[k];
  if (!v) throw new Error(`${k} is not set`);
  return v;
};
const keyId = env("ASC_KEY_ID");
const issuer = env("ASC_ISSUER_ID");
const pem = env("ASC_KEY_CONTENT");

function token(): string {
  const now = Math.floor(Date.now() / 1000);
  const b64 = (o: object) => Buffer.from(JSON.stringify(o)).toString("base64url");
  const unsigned = `${b64({ alg: "ES256", kid: keyId, typ: "JWT" })}.${b64({
    iss: issuer,
    iat: now,
    exp: now + 1100,
    aud: "appstoreconnect-v1",
  })}`;
  // JWT wants the raw r||s signature, not DER.
  const sig = createSign("SHA256").update(unsigned).sign({ key: pem, dsaEncoding: "ieee-p1363" });
  return `${unsigned}.${sig.toString("base64url")}`;
}

type Res = { id: string; type: string; attributes?: Record<string, unknown>; relationships?: Record<string, { data?: unknown }> };

async function call(method: string, path: string, body?: object): Promise<{ status: number; json: any }> {
  const res = await fetch(API + path, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  return { status: res.status, json: text ? JSON.parse(text) : {} };
}

async function get(path: string): Promise<any> {
  const { status, json } = await call("GET", path);
  if (status !== 200) throw new Error(`GET ${path}: HTTP ${status} ${JSON.stringify(json.errors ?? json)}`);
  return json;
}

const q = (o: Record<string, string>) => new URLSearchParams(o).toString();

const app = (await get(`/v1/apps?${q({ "filter[bundleId]": BUNDLE_ID, limit: "1" })}`)).data[0] as Res | undefined;
if (!app) throw new Error(`no app with bundle id ${BUNDLE_ID}`);

// 1. Wait for the build to show up and finish processing.
let build: Res | undefined;
const deadline = Date.now() + WAIT_MIN * 60_000;
for (;;) {
  const json = await get(
    `/v1/builds?${q({
      "filter[app]": app.id,
      "filter[version]": buildNumber,
      "fields[builds]": "version,processingState,usesNonExemptEncryption,appEncryptionDeclaration",
      include: "appEncryptionDeclaration",
      limit: "1",
    })}`,
  );
  build = json.data[0];
  const state = build?.attributes?.processingState as string | undefined;
  if (state === "VALID") break;
  if (state === "FAILED" || state === "INVALID") throw new Error(`build ${buildNumber} is ${state}`);
  if (Date.now() > deadline) throw new Error(`build ${buildNumber} not processed after ${WAIT_MIN} min (${state ?? "not found"})`);
  console.log(`build ${buildNumber}: ${state ?? "not there yet"}, waiting ${POLL_S} s`);
  await Bun.sleep(POLL_S * 1000);
}
if (build!.relationships?.appEncryptionDeclaration?.data) {
  console.log(`build ${buildNumber} already has its compliance answer`);
  process.exit(0);
}

// 2. The newest approved declaration that says what wimg does.
const decls = ((await get(`/v1/appEncryptionDeclarations?${q({ "filter[app]": app.id, limit: "50" })}`)).data ?? []) as Res[];
for (const d of decls) console.log(`declaration ${d.id}: ${JSON.stringify(d.attributes)}`);
const fits = decls
  .filter((d) => {
    const a = d.attributes ?? {};
    return (
      a.appEncryptionDeclarationState === "APPROVED" &&
      a.containsProprietaryCryptography === false &&
      a.availableOnFrenchStore === false
    );
  })
  .sort((x, y) => String(y.attributes?.createdDate ?? "").localeCompare(String(x.attributes?.createdDate ?? "")));
const decl = fits[0];
if (!decl) {
  console.log("::warning::no approved encryption declaration matches; answer Missing Compliance in App Store Connect once");
  process.exit(0);
}

// 3. Attach it. Newer API: the build's relationship; older: the declaration's builds.
let r = await call("PATCH", `/v1/builds/${build!.id}/relationships/appEncryptionDeclaration`, {
  data: { type: "appEncryptionDeclarations", id: decl.id },
});
if (r.status >= 300) {
  console.log(`PATCH build relationship: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}; trying the declaration's builds`);
  r = await call("POST", `/v1/appEncryptionDeclarations/${decl.id}/relationships/builds`, {
    data: [{ type: "builds", id: build!.id }],
  });
}
if (r.status >= 300) throw new Error(`could not attach declaration ${decl.id}: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}`);
console.log(`build ${buildNumber}: compliance answer attached (declaration ${decl.id})`);
