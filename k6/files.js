// Stepwise arrival-rate ramp of file downloads through the delivery route (webiny-js #6323: files
// are streamed from storage instead of read into memory whole).
//
//   FILES      what setup() uploads, as label:size-in-KB:count, comma separated
//              (default "small:200:20,medium:5120:5,large:51200:2", i.e. 200 KB, 5 MB, 50 MB)
//   MIX        share of downloads per label, label:weight, comma separated
//              (default "small:80,medium:15,large:5")
//   START, STEP, STEP_SEC, MAX_STEPS, SETTLE_SEC, HOLD_RATE, HOLD_SEC   as in ramp.js, in downloads/s
//
// setup() logs in as the admin user (ADMIN_EMAIL, ADMIN_PASSWORD; the load-test API key has no
// file manager permissions), uploads each file the way the Admin does (getPreSignedPostPayload,
// POST to the upload route, createFile), and hands the files' `src` URLs to the ramp. The files
// are application/octet-stream, so delivery never loads sharp (bundled for darwin only).
//
// Every download is tagged with its `step` and its size label as `op`. The run aborts once more
// than 1% of a step's downloads fail, or the small files' p95 goes over 1 s: the large ones take
// as long as the bandwidth needs, so only the small ones say whether the server keeps up.
import http from "k6/http";
import exec from "k6/execution";
import { Rate } from "k6/metrics";

const API = __ENV.API_URL || "http://nginx:3002";
const FILES = (__ENV.FILES || "small:200:20,medium:5120:5,large:51200:2").split(",").map(entry => {
    const [label, kb, count] = entry.split(":");
    return { label, kb: Number(kb), count: Number(count) };
});
const MIX = (__ENV.MIX || "small:80,medium:15,large:5").split(",").map(entry => {
    const [label, weight] = entry.split(":");
    return { label, weight: Number(weight) };
});
const START = Number(__ENV.START || 10);
const STEP = Number(__ENV.STEP || 10);
const STEP_SEC = Number(__ENV.STEP_SEC || 60);
const MAX_STEPS = Number(__ENV.MAX_STEPS || 40);
const SETTLE_SEC = Number(__ENV.SETTLE_SEC || 15);
const HOLD_RATE = __ENV.HOLD_RATE ? Number(__ENV.HOLD_RATE) : null;
const HOLD_SEC = Number(__ENV.HOLD_SEC || 600);

const failed = new Rate("failed");

const stages = [];
if (HOLD_RATE) {
    stages.push({ target: HOLD_RATE, duration: "1s" }, { target: HOLD_RATE, duration: `${HOLD_SEC - 1}s` });
} else {
    for (let i = 0; i < MAX_STEPS; i++) {
        const rate = START + i * STEP;
        stages.push({ target: rate, duration: "1s" }, { target: rate, duration: `${STEP_SEC - 1}s` });
    }
}

const thresholds = { failed: [{ threshold: "rate<0.5", abortOnFail: true }] };
if (!HOLD_RATE) {
    for (let i = 1; i <= MAX_STEPS; i++) {
        thresholds[`http_req_duration{settled:${i},op:small}`] = [
            { threshold: "p(95)<1000", abortOnFail: true }
        ];
        thresholds[`failed{settled:${i}}`] = [{ threshold: "rate<0.01", abortOnFail: true }];
    }
}

export const options = {
    scenarios: {
        ramp: {
            executor: "ramping-arrival-rate",
            startRate: HOLD_RATE || START,
            timeUnit: "1s",
            preAllocatedVUs: 50,
            maxVUs: Number(__ENV.MAX_VUS || 800),
            stages
        }
    },
    thresholds,
    setupTimeout: __ENV.SETUP_TIMEOUT || "300s",
    summaryTrendStats: ["avg", "min", "med", "p(90)", "p(95)", "p(99)", "max"],
    // The bodies are counted in data_received and checked by length, not kept.
    discardResponseBodies: true
};

const gql = (path, token, query, variables) => {
    const res = http.post(`${API}${path}`, JSON.stringify({ query, variables }), {
        headers: { "content-type": "application/json", authorization: `Bearer ${token}` },
        tags: { phase: "setup" },
        responseType: "text"
    });
    if (res.status !== 200) {
        throw new Error(`${path} returned ${res.status}: ${res.body}`);
    }
    const body = res.json();
    if (body.errors) {
        throw new Error(`${path}: ${JSON.stringify(body.errors)}`);
    }
    return body.data;
};

const LOGIN = `mutation ($email: String!, $password: String!) {
    selfHostedAuthLogin(email: $email, password: $password) { data { token } error { message } }
}`;
const PRESIGN = `query ($data: PreSignedPostPayloadInput!) {
    fileManager { getPreSignedPostPayload(data: $data) { data { data file { id key name type size } } error { message } } }
}`;
const CREATE = `mutation ($data: FmFileCreateInput!) {
    fileManager { createFile(data: $data) { data { id src } error { message code } } }
}`;

const upload = (token, label, kb, index) => {
    const name = `lt-${label}-${index}.bin`;
    const size = kb * 1024;
    const presign = gql("/graphql", token, PRESIGN, {
        data: { name, type: "application/octet-stream", size }
    }).fileManager.getPreSignedPostPayload;
    if (presign.error) {
        throw new Error(`getPreSignedPostPayload: ${presign.error.message}`);
    }
    const { data: post, file } = presign.data;
    const form = { ...post.fields, file: http.file("x".repeat(size), name, "application/octet-stream") };
    const sent = http.post(post.url, form, { tags: { phase: "setup" }, timeout: "300s" });
    if (sent.status >= 300) {
        throw new Error(`upload of ${name} returned ${sent.status}: ${sent.body}`);
    }
    const created = gql("/graphql", token, CREATE, {
        data: { id: file.id, key: file.key, name, type: file.type, size, location: { folderId: "root" } }
    }).fileManager.createFile;
    if (created.error) {
        throw new Error(`createFile: ${created.error.message}`);
    }
    return { label, size, src: created.data.src };
};

export function setup() {
    const login = gql("/graphql", "", LOGIN, {
        email: __ENV.ADMIN_EMAIL,
        password: __ENV.ADMIN_PASSWORD
    }).selfHostedAuthLogin;
    if (!login.data) {
        throw new Error(`login failed: ${JSON.stringify(login.error)}`);
    }
    const files = {};
    for (const { label, kb, count } of FILES) {
        files[label] = [];
        for (let i = 0; i < count; i++) {
            files[label].push(upload(login.data.token, label, kb, i));
        }
    }
    // Each file once before the ramp: the first request for a key is the only one that can miss.
    for (const label of Object.keys(files)) {
        for (const f of files[label]) {
            const res = http.get(f.src, { tags: { phase: "setup" } });
            if (res.status !== 200) {
                throw new Error(`${f.src} returned ${res.status}`);
            }
        }
    }
    return { files };
}

const tagsNow = () => {
    // From the scenario's start, not the test run's: setup() comes before it.
    const elapsed = (Date.now() - exec.scenario.startTime) / 1000;
    const step = HOLD_RATE ? 1 : Math.min(MAX_STEPS, Math.floor(elapsed / STEP_SEC) + 1);
    const tags = { step: String(step) };
    if (HOLD_RATE || elapsed % STEP_SEC >= SETTLE_SEC) {
        tags.settled = String(step);
    }
    return tags;
};

const totalWeight = MIX.reduce((sum, m) => sum + m.weight, 0);
const pickLabel = () => {
    let r = Math.random() * totalWeight;
    for (const m of MIX) {
        r -= m.weight;
        if (r < 0) {
            return m.label;
        }
    }
    return MIX[MIX.length - 1].label;
};

export default function (data) {
    const label = pickLabel();
    const list = data.files[label];
    const f = list[Math.floor(Math.random() * list.length)];
    const tags = { ...tagsNow(), op: label };
    const res = http.get(f.src, { tags, timeout: "120s" });
    // A streamed body has no content-length, so a download cut short still has status 200; the
    // HTTP client then reports the early end (unexpected EOF) in res.error.
    failed.add(res.status !== 200 || res.error !== "", tags);
}
