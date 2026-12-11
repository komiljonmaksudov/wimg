#!/usr/bin/env bun
// Puts a release on the App Store:
//   - creates iOS version <version> (or reuses/renames the one being edited),
//   - attaches the build,
//   - sets "What's New" from docs/play-whats-new/<locale>.txt (same notes as Play),
//   - release type "automatically after approval",
//   - submits it for review, but only when every store language got notes for
//     this version and the build has its export compliance answer. Otherwise
//     the version stays prepared and a warning says what's missing.
//
//   bun scripts/asc-appstore.ts <version> <build number>     (e.g. 1.0.6 1765263000)
//
// Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_CONTENT. Run after asc-encryption.ts
// (a build without its compliance answer can be attached but not submitted).

import { readFileSync } from "node:fs";
import { call, findApp, get, q, send, waitForBuild, type Res } from "./asc-api.ts";

const [version, buildNumber] = process.argv.slice(2);
if (!version || !buildNumber) throw new Error("usage: bun scripts/asc-appstore.ts <version> <build number>");

// States in which App Store Connect still lets a version be edited.
// READY_FOR_REVIEW: added to a submission that wasn't sent (a failed run).
const EDITABLE = new Set([
  "PREPARE_FOR_SUBMISSION",
  "READY_FOR_REVIEW",
  "WAITING_FOR_EXPORT_COMPLIANCE",
  "DEVELOPER_REJECTED",
  "REJECTED",
  "METADATA_REJECTED",
  "INVALID_BINARY",
]);
const stateOf = (v: Res) => String(v.attributes?.appVersionState ?? v.attributes?.appStoreState ?? "");

const app = await findApp();
const build = await waitForBuild(app.id, buildNumber, 10);

// 1. The version to fill in.
const versions = ((await get(
  `/v1/apps/${app.id}/appStoreVersions?${q({ "filter[platform]": "IOS", limit: "50" })}`,
)).data ?? []) as Res[];
for (const v of versions) console.log(`version ${v.attributes?.versionString}: ${stateOf(v)}`);

let target = versions.find((v) => v.attributes?.versionString === version);
if (target && !EDITABLE.has(stateOf(target))) {
  console.log(`version ${version} is ${stateOf(target)}; nothing to prepare`);
  process.exit(0);
}
if (!target) {
  const editing = versions.find((v) => EDITABLE.has(stateOf(v)));
  if (editing) {
    // Apple allows one editable version: move it to the new number.
    console.log(`renaming editable version ${editing.attributes?.versionString} to ${version}`);
    target = (await send("PATCH", `/v1/appStoreVersions/${editing.id}`, {
      data: { type: "appStoreVersions", id: editing.id, attributes: { versionString: version } },
    })).data as Res;
  } else {
    const r = await call("POST", "/v1/appStoreVersions", {
      data: {
        type: "appStoreVersions",
        attributes: { platform: "IOS", versionString: version, releaseType: "AFTER_APPROVAL" },
        relationships: { app: { data: { type: "apps", id: app.id } } },
      },
    });
    if (r.status >= 300) {
      // Typically: another version is waiting for or in review.
      console.log(`::warning::could not create version ${version}: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}`);
      process.exit(0);
    }
    target = r.json.data as Res;
    console.log(`created version ${version}`);
  }
}
const v = target!;

// 2. Release automatically once approved, with this build.
await send("PATCH", `/v1/appStoreVersions/${v.id}`, {
  data: { type: "appStoreVersions", id: v.id, attributes: { releaseType: "AFTER_APPROVAL" } },
});
await send("PATCH", `/v1/appStoreVersions/${v.id}/relationships/build`, { data: { type: "builds", id: build.id } });
console.log(`version ${version}: build ${buildNumber} attached, released automatically after approval`);

// 3. "What's New" per store language, from the Play notes (first line "# <version>").
const notesDir = new URL("../docs/play-whats-new/", import.meta.url).pathname;
function notesFor(locale: string): string | undefined {
  const lang = locale.split("-")[0];
  for (const file of [locale, lang === "de" ? "de-DE" : lang === "en" ? "en-US" : ""]) {
    if (!file) continue;
    let text: string;
    try {
      text = readFileSync(`${notesDir}${file}.txt`, "utf8");
    } catch {
      continue;
    }
    const [head, ...rest] = text.split("\n");
    if (head.trim() !== `# ${version}`) {
      console.log(`::warning::docs/play-whats-new/${file}.txt is for "${head.trim()}", not ${version}; "What's New" left empty`);
      return undefined;
    }
    // "ios:" lines are App-Store-only (prefix dropped), "android:" lines Play-only.
    return rest
      .filter((l) => !l.startsWith("android:"))
      .map((l) => l.replace(/^ios:\s*/, ""))
      .join("\n")
      .trim();
  }
  return undefined;
}

// An app's first version has no "What's New" (Apple rejects the field).
const RELEASED = new Set(["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE"]);
const firstVersion = !versions.some((x) => x.id !== v.id && RELEASED.has(stateOf(x)));
const locs = firstVersion
  ? []
  : (((await get(`/v1/appStoreVersions/${v.id}/appStoreVersionLocalizations?limit=50`)).data ?? []) as Res[]);
let notesOk = firstVersion || locs.length > 0;
if (firstVersion) console.log(`version ${version} is the app's first: no "What's New"`);
for (const loc of locs) {
  const locale = String(loc.attributes?.locale ?? "");
  const notes = notesFor(locale);
  if (!notes) {
    console.log(`${locale}: no notes`);
    notesOk = false;
    continue;
  }
  const r = await call("PATCH", `/v1/appStoreVersionLocalizations/${loc.id}`, {
    data: { type: "appStoreVersionLocalizations", id: loc.id, attributes: { whatsNew: notes } },
  });
  if (r.status >= 300) notesOk = false;
  console.log(r.status < 300 ? `${locale}: "What's New" set` : `::warning::${locale}: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}`);
}

// 4. Submit for review, only when nothing is missing. Otherwise the version
// stays prepared and the warning says what to finish by hand.
const fresh = await get(
  `/v1/builds/${build.id}?${q({ "fields[builds]": "appEncryptionDeclaration,usesNonExemptEncryption", include: "appEncryptionDeclaration" })}`,
);
// Answered: a declaration attached, or the answer set on the build itself (by hand
// or copied by asc-encryption.ts). Apple refuses the submission if it isn't enough.
const compliant = Boolean(fresh.data?.relationships?.appEncryptionDeclaration?.data) || typeof fresh.data?.attributes?.usesNonExemptEncryption === "boolean";
if (!notesOk || !compliant) {
  console.log(
    `::warning::iOS ${version} prepared but not submitted (${!notesOk ? "What's New missing" : "export compliance not answered"}); ` +
      "finish it in App Store Connect → Add for Review → Submit",
  );
  process.exit(0);
}

// The app store versions inside a review submission.
async function versionsIn(subId: string): Promise<string[]> {
  const items = ((await get(`/v1/reviewSubmissions/${subId}/items?${q({ include: "appStoreVersion", limit: "50" })}`)).data ?? []) as Res[];
  return items.map((i) => String((i.relationships?.appStoreVersion?.data as { id?: string } | undefined)?.id ?? "other item"));
}

// Reuse an open (not yet sent) review submission, but only if it holds
// nothing except this version; else open one.
const open = ((await get(
  `/v1/reviewSubmissions?${q({ "filter[app]": app.id, "filter[platform]": "IOS", "filter[state]": "READY_FOR_REVIEW", limit: "1" })}`,
)).data ?? []) as Res[];
if (open[0]) {
  const others = (await versionsIn(open[0].id)).filter((id) => id !== v.id);
  if (others.length > 0) {
    console.log(`::warning::an unsent review submission already holds other items (${others.join(", ")}); not submitting iOS ${version}. Finish it in App Store Connect.`);
    process.exit(0);
  }
}
const sub = open[0] ?? ((await send("POST", "/v1/reviewSubmissions", {
  data: {
    type: "reviewSubmissions",
    attributes: { platform: "IOS" },
    relationships: { app: { data: { type: "apps", id: app.id } } },
  },
})).data as Res);
const item = await call("POST", "/v1/reviewSubmissionItems", {
  data: {
    type: "reviewSubmissionItems",
    relationships: {
      reviewSubmission: { data: { type: "reviewSubmissions", id: sub.id } },
      appStoreVersion: { data: { type: "appStoreVersions", id: v.id } },
    },
  },
});
// A 409 is fine only when the version is already in this submission
// (a rerun); otherwise it's a real refusal (missing metadata, etc.).
if (item.status >= 300 && !(item.status === 409 && (await versionsIn(sub.id)).includes(v.id))) {
  throw new Error(`could not add ${version} to the review submission: HTTP ${item.status} ${JSON.stringify(item.json.errors ?? item.json)}`);
}
await send("PATCH", `/v1/reviewSubmissions/${sub.id}`, {
  data: { type: "reviewSubmissions", id: sub.id, attributes: { submitted: true } },
});
console.log(`iOS ${version} submitted for review; it goes live by itself once Apple approves it`);
