// App Store Connect API helpers shared by the asc-*.ts scripts.
// Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_CONTENT (the .p8 text).

import { createSign } from "node:crypto";

export const BUNDLE_ID = "com.wimg.app";
const API = "https://api.appstoreconnect.apple.com";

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

export type Res = {
  id: string;
  type: string;
  attributes?: Record<string, unknown>;
  relationships?: Record<string, { data?: unknown }>;
};

export async function call(method: string, path: string, body?: object): Promise<{ status: number; json: any }> {
  const res = await fetch(API + path, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json: any = {};
  try {
    json = text ? JSON.parse(text) : {};
  } catch {
    json = { body: text.slice(0, 200) }; // e.g. an HTML 502 page
  }
  return { status: res.status, json };
}

export async function get(path: string): Promise<any> {
  const { status, json } = await call("GET", path);
  if (status !== 200) throw new Error(`GET ${path}: HTTP ${status} ${JSON.stringify(json.errors ?? json)}`);
  return json;
}

/** call() that throws on anything but 2xx. */
export async function send(method: string, path: string, body?: object): Promise<any> {
  const { status, json } = await call(method, path, body);
  if (status >= 300) throw new Error(`${method} ${path}: HTTP ${status} ${JSON.stringify(json.errors ?? json)}`);
  return json;
}

export const q = (o: Record<string, string>) => new URLSearchParams(o).toString();

export async function findApp(): Promise<Res> {
  const app = (await get(`/v1/apps?${q({ "filter[bundleId]": BUNDLE_ID, limit: "1" })}`)).data[0] as Res | undefined;
  if (!app) throw new Error(`no app with bundle id ${BUNDLE_ID}`);
  return app;
}

/** Waits until the build with this CFBundleVersion is processed (VALID). */
export async function waitForBuild(appId: string, buildNumber: string, waitMin = 45, pollS = 30): Promise<Res> {
  const deadline = Date.now() + waitMin * 60_000;
  for (;;) {
    const r = await call(
      "GET",
      `/v1/builds?${q({
        "filter[app]": appId,
        "filter[version]": buildNumber,
        "fields[builds]": "version,processingState,usesNonExemptEncryption,appEncryptionDeclaration",
        include: "appEncryptionDeclaration",
        limit: "1",
      })}`,
    );
    // Apple hiccups (429, 5xx) during a long wait: try again on the next poll.
    if (r.status === 429 || r.status >= 500) {
      if (Date.now() > deadline) throw new Error(`build ${buildNumber}: HTTP ${r.status} until the deadline`);
      console.log(`build ${buildNumber}: HTTP ${r.status}, retrying in ${pollS} s`);
      await Bun.sleep(pollS * 1000);
      continue;
    }
    if (r.status !== 200) throw new Error(`GET /v1/builds: HTTP ${r.status} ${JSON.stringify(r.json.errors ?? r.json)}`);
    const build = r.json.data?.[0] as Res | undefined;
    const state = build?.attributes?.processingState as string | undefined;
    if (build && state === "VALID") return build;
    if (state === "FAILED" || state === "INVALID") throw new Error(`build ${buildNumber} is ${state}`);
    if (Date.now() > deadline) throw new Error(`build ${buildNumber} not processed after ${waitMin} min (${state ?? "not found"})`);
    console.log(`build ${buildNumber}: ${state ?? "not there yet"}, waiting ${pollS} s`);
    await Bun.sleep(pollS * 1000);
  }
}
