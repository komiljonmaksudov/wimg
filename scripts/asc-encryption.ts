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

import { call, findApp, get, q, waitForBuild, type Res } from "./asc-api.ts";

const buildNumber = process.argv[2];
if (!buildNumber) throw new Error("usage: bun scripts/asc-encryption.ts <build number>");

const app = await findApp();

// 1. Wait for the build to show up and finish processing.
const build = await waitForBuild(app.id, buildNumber);
if (build.relationships?.appEncryptionDeclaration?.data) {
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
let r = await call("PATCH", `/v1/builds/${build.id}/relationships/appEncryptionDeclaration`, {
  data: { type: "appEncryptionDeclarations", id: decl.id },
});
if (r.status >= 300) {
  console.log(`PATCH build relationship: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}; trying the declaration's builds`);
  r = await call("POST", `/v1/appEncryptionDeclarations/${decl.id}/relationships/builds`, {
    data: [{ type: "builds", id: build.id }],
  });
}
if (r.status >= 300) throw new Error(`could not attach declaration ${decl.id}: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}`);
console.log(`build ${buildNumber}: compliance answer attached (declaration ${decl.id})`);
