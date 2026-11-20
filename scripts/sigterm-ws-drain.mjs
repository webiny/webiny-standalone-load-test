// A mutation in flight on a process that gets SIGTERM: does its websocket message still reach
// sockets on the other process? Driven by scripts/sigterm-ws-drain.sh, which holds the CMS entries table
// locked (so the mutation waits in Postgres) and sends the signal.
//
// Logs in through MUTATE_URL, opens SOCKETS sockets on WS_URL (the other process), checks that a
// folder created through MUTATE_URL reaches all of them (control), then writes READY and waits for
// GO. On GO it creates one more folder through MUTATE_URL and reports its HTTP result and, per
// socket, when its `aco.folder.created` arrived. Times are ms since the epoch, so the shell can line
// them up with the signal.
//
// Env: MUTATE_URL (http://api-1:3000), WS_URL (ws://api-2:3000/ws), SOCKETS (5), ADMIN_EMAIL,
// ADMIN_PASSWORD, READY, GO, OUT, WAIT_MS (15000: how long to wait for messages after the response).
import fs from "node:fs";
import crypto from "node:crypto";

const MUTATE_URL = process.env.MUTATE_URL || "http://api-1:3000";
const WS_URL = process.env.WS_URL || "ws://api-2:3000/ws";
const SOCKETS = Number(process.env.SOCKETS || 5);
const WAIT_MS = Number(process.env.WAIT_MS || 15000);
const { READY, GO, OUT } = process.env;

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const log = (...args) => console.log(new Date().toISOString(), ...args);

const login = await fetch(`${MUTATE_URL}/graphql`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
        query: `mutation ($email: String!, $password: String!) { selfHostedAuthLogin(email: $email, password: $password) { data { token } } }`,
        variables: { email: process.env.ADMIN_EMAIL, password: process.env.ADMIN_PASSWORD }
    })
}).then(res => res.json());
const TOKEN = login.data?.selfHostedAuthLogin?.data?.token;
if (!TOKEN) {
    throw new Error(`login failed: ${JSON.stringify(login)}`);
}

// folder id -> [arrival time per socket index]
const arrivals = new Map();
const closes = [];
const sockets = await Promise.all(
    Array.from({ length: SOCKETS }, (_, index) => {
        return new Promise((resolve, reject) => {
            const ws = new WebSocket(`${WS_URL}?token=${encodeURIComponent(TOKEN)}&tenant=root`);
            ws.addEventListener("open", () => resolve(ws));
            ws.addEventListener("error", () => reject(new Error(`socket ${index} failed to open`)));
            ws.addEventListener("close", event => closes.push({ index, code: event.code, at: Date.now() }));
            ws.addEventListener("message", event => {
                let message;
                try {
                    message = JSON.parse(event.data);
                } catch {
                    return;
                }
                // 6.6.0-alpha.10 sends `aco.folder.created`; later builds send `record.changed`.
                const created =
                    message?.action === "aco.folder.created" ||
                    (message?.action === "record.changed" &&
                        message.data?.type === "aco.folder" &&
                        message.data?.change === "created");
                if (!created) {
                    return;
                }
                const id = message.data.id;
                const list = arrivals.get(id) ?? [];
                list[index] = Date.now();
                arrivals.set(id, list);
            });
        });
    })
);
log(`${sockets.length} sockets open on ${WS_URL}`);
// Let the connections land in the registry before anything is sent to them.
await sleep(1500);

const createFolder = async label => {
    const tag = crypto.randomBytes(6).toString("hex");
    const sentAt = Date.now();
    try {
        const res = await fetch(`${MUTATE_URL}/graphql`, {
            method: "POST",
            headers: { "content-type": "application/json", authorization: `Bearer ${TOKEN}` },
            body: JSON.stringify({
                query: `mutation ($data: FolderCreateInput!) { aco { createFolder(data: $data) { data { id } error { message } } } }`,
                variables: { data: { title: `${label} ${tag}`, slug: `${label}-${tag}`, type: "ws-load-test" } }
            })
        });
        const body = await res.json().catch(() => null);
        return {
            sentAt,
            respondedAt: Date.now(),
            status: res.status,
            connection: res.headers.get("connection"),
            id: body?.data?.aco?.createFolder?.data?.id ?? null,
            error: body?.errors ?? body?.data?.aco?.createFolder?.error ?? null
        };
    } catch (error) {
        return { sentAt, respondedAt: Date.now(), status: null, error: `${error.message} ${error.cause?.code ?? ""}`.trim() };
    }
};

const waitForArrivals = async id => {
    const until = Date.now() + WAIT_MS;
    while (Date.now() < until && (arrivals.get(id) ?? []).filter(Boolean).length < SOCKETS) {
        await sleep(50);
    }
    return arrivals.get(id) ?? [];
};

const control = await createFolder("control");
const controlArrivals = control.id ? await waitForArrivals(control.id) : [];
log(`control: status ${control.status}, delivered to ${controlArrivals.filter(Boolean).length}/${SOCKETS}`);
if (!control.id || controlArrivals.filter(Boolean).length < SOCKETS) {
    console.log(JSON.stringify({ control, controlArrivals }, null, 2));
    throw new Error("control message did not reach every socket; the setup is wrong, not the shutdown");
}

if (READY) {
    fs.writeFileSync(READY, String(Date.now()));
}
while (GO && !fs.existsSync(GO)) {
    await sleep(20);
}

log("sending the slow mutation");
const slow = await createFolder("drain");
log(`slow mutation answered: status ${slow.status}, id ${slow.id}, error ${JSON.stringify(slow.error)}`);
const slowArrivals = slow.id ? await waitForArrivals(slow.id) : [];
const report = {
    control: { ...control, deliveredMs: controlArrivals.map(at => at - control.sentAt) },
    slow: {
        ...slow,
        delivered: `${slowArrivals.filter(Boolean).length}/${SOCKETS}`,
        arrivals: slowArrivals
    },
    socketCloses: closes
};
console.log(JSON.stringify(report, null, 2));
if (OUT) {
    fs.writeFileSync(OUT, JSON.stringify(report, null, 2));
}
for (const ws of sockets) {
    ws.close(1000);
}
await sleep(200);
process.exit(0);
