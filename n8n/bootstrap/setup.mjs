// Post-start setup run by the `n8n-setup` service.
// 1. Creates the demo owner account (only if n8n still shows the first-run setup screen).
// 2. Waits until the production webhook answers.
// 3. Writes /tmp/setup.done and stays idle. The service healthcheck looks for that file, so
//    `docker compose up --wait` returns only when the first demo request will succeed.
//    (A container that exits, even with code 0, makes `up --wait` fail.)
import { rmSync, writeFileSync } from "node:fs";
const base = process.env.N8N_INTERNAL_URL ?? "http://n8n:5678";
const email = process.env.N8N_OWNER_EMAIL;
const password = process.env.N8N_OWNER_PASSWORD;
const webhook = `${base}/webhook/order-status-events`;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function getSettings() {
  // `docker compose restart` ignores depends_on, so n8n may still be starting: retry.
  for (let i = 1; i <= 60; i++) {
    try {
      const res = await fetch(`${base}/rest/settings`);
      if (res.ok) return await res.json();
      console.log(`[n8n-setup] n8n not ready yet: HTTP ${res.status}`);
    } catch (err) {
      console.log(`[n8n-setup] n8n not reachable yet: ${err.cause?.code ?? err.message}`);
    }
    await sleep(2000);
  }
  throw new Error("n8n did not become reachable in 120 s");
}

async function ownerSetup() {
  const settings = await getSettings();
  const needsSetup = settings?.data?.userManagement?.showSetupOnFirstLoad;
  if (!needsSetup) {
    console.log("[n8n-setup] owner account already exists");
    return;
  }
  const res = await fetch(`${base}/rest/owner/setup`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email, firstName: "Demo", lastName: "Operator", password }),
  });
  if (!res.ok) throw new Error(`owner setup failed: HTTP ${res.status} ${await res.text()}`);
  console.log(`[n8n-setup] created demo owner ${email}`);
}

async function waitForWebhook() {
  // An empty object is an INVALID_EVENT: answered by the workflow with 400, carrier not called.
  for (let i = 1; i <= 60; i++) {
    try {
      const res = await fetch(webhook, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ readiness_probe: true }),
      });
      const body = await res.json().catch(() => ({}));
      if (res.status === 400 && body.outcome === "INVALID_EVENT") {
        console.log(`[n8n-setup] webhook ready (attempt ${i})`);
        return;
      }
      console.log(`[n8n-setup] webhook not ready yet: HTTP ${res.status}`);
    } catch (err) {
      console.log(`[n8n-setup] webhook not reachable yet: ${err.message}`);
    }
    await sleep(2000);
  }
  throw new Error("webhook did not become ready in 120 s");
}

process.on("SIGTERM", () => process.exit(0));
// /tmp survives a container restart: drop the old marker so the healthcheck reflects this run.
rmSync("/tmp/setup.done", { force: true });
await ownerSetup();
await waitForWebhook();
writeFileSync("/tmp/setup.done", new Date().toISOString());
console.log("[n8n-setup] setup complete; idling so the healthcheck can report ready");
setInterval(() => {}, 1 << 30);
