// Charts for REPORT-alpha13.md, from the three runs' own files: k6.json.gz (p95 per step and per
// operation, settled part only, as steps.mjs does), stats.csv (CPU per API process) and the
// LTMON lines in logs/ (RSS, event-loop lag). Every number is per ramp step, so the x axis is the
// load the step offered.
//   node report/alpha13-charts.mjs        writes report/alpha13/*.svg and report/alpha13/data.json
// Colors: the dataviz reference palette's first three categorical slots, validated on the light
// surface (one contrast WARN on aqua, so every line is labeled directly).
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const out = path.join(root, "report", "alpha13");
fs.mkdirSync(out, { recursive: true });

const RUNS = {
    files: { dir: "results/20261127-122810-files-ramp", start: 10, step: 10 },
    read: { dir: "results/20261127-123934-read-ramp", start: 20, step: 20 },
    mixed: { dir: "results/20261127-125046-mixed-ramp", start: 20, step: 20 }
};

const p95 = values => {
    if (values.length === 0) return null;
    const sorted = [...values].sort((a, b) => a - b);
    return sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * 0.95) - 1)];
};
const mean = values => (values.length ? values.reduce((a, b) => a + b, 0) / values.length : null);

const readRun = async ({ dir, start, step }) => {
    const steps = {};
    const lines = readline.createInterface({
        input: fs.createReadStream(path.join(root, dir, "k6.json.gz")).pipe(zlib.createGunzip())
    });
    for await (const line of lines) {
        if (!line.includes('"http_req_duration"') || !line.includes('"Point"')) continue;
        const { data } = JSON.parse(line);
        const s = data.tags.step;
        if (!s) continue;
        const t = Date.parse(data.time);
        steps[s] ??= { from: t, to: t, settled: {}, all: [] };
        const st = steps[s];
        st.from = Math.min(st.from, t);
        st.to = Math.max(st.to, t);
        if (data.tags.settled) {
            const op = data.tags.op || "all";
            (st.settled[op] ??= []).push(data.value);
            st.all.push(data.value);
        }
    }
    // stats.csv has times of day only; the runs are all on the day the k6 points carry.
    const day = new Date(Math.min(...Object.values(steps).map(s => s.from))).toISOString().slice(0, 10);
    const cpu = [];
    for (const row of fs.readFileSync(path.join(root, dir, "stats.csv"), "utf8").trim().split("\n").slice(1)) {
        const [time, name, value] = row.split(",");
        if (name !== "api-1" && name !== "api-2") continue;
        cpu.push({ t: Date.parse(`${day}T${time}Z`), name, value: parseFloat(value) });
    }
    const mon = [];
    for (const proc of ["api-1", "api-2"]) {
        for (const line of fs.readFileSync(path.join(root, dir, "logs", `${proc}.log`), "utf8").split("\n")) {
            const at = line.indexOf("LTMON ");
            if (at < 0) continue;
            const d = JSON.parse(line.slice(at + 6));
            mon.push({ t: Date.parse(d.t), proc, rss: d.rssMb, lag: d.eldP99Ms });
        }
    }
    const result = [];
    for (const [s, st] of Object.entries(steps).sort((a, b) => Number(a[0]) - Number(b[0]))) {
        const inStep = x => x.t >= st.from && x.t <= st.to;
        const row = { step: Number(s), rate: start + (Number(s) - 1) * step, p95: p95(st.all) };
        for (const [op, values] of Object.entries(st.settled)) {
            row[`p95_${op}`] = p95(values);
        }
        for (const proc of ["api-1", "api-2"]) {
            const c = cpu.filter(x => x.name === proc && inStep(x)).map(x => x.value);
            const m = mon.filter(x => x.proc === proc && inStep(x));
            row[`cpu_${proc}`] = mean(c);
            row[`rss_${proc}`] = m.length ? Math.max(...m.map(x => x.rss)) : null;
            row[`lag_${proc}`] = m.length ? Math.max(...m.map(x => x.lag)) : null;
        }
        // The aborted step ran only part of a minute: kept, and marked.
        row.aborted = st.to - st.from < 50000;
        result.push(row);
    }
    return result;
};

const data = {};
for (const [name, run] of Object.entries(RUNS)) {
    data[name] = await readRun(run);
}
fs.writeFileSync(path.join(out, "data.json"), JSON.stringify(data, null, 2));

// ---- drawing -------------------------------------------------------------------------------
const C = { blue: "#2a78d6", orange: "#eb6834", aqua: "#1baf7a" };
const INK = "#1d2433";
const MUTED = "#5b6475";
const GRID = "#e3e6ec";
const SURFACE = "#fcfcfb";
const W = 720;
const H = 300;
const M = { top: 50, right: 110, bottom: 44, left: 62 };

const fmt = v => (v >= 1000 ? `${(v / 1000).toLocaleString("en", { maximumFractionDigits: 1 })} s` : `${Math.round(v)}`);

const chart = ({ title, xLabel, yLabel, series, xTicks, yTicks, yMax, yLog, refs = [], yFmt = fmt }) => {
    const pw = W - M.left - M.right;
    const ph = H - M.top - M.bottom;
    const xs = series.flatMap(s => s.points.map(p => p[0]));
    const xMin = Math.min(...xTicks, ...xs);
    const xMax = Math.max(...xTicks, ...xs);
    const yMin = yLog ? yTicks[0] : 0;
    const x = v => M.left + ((v - xMin) / (xMax - xMin)) * pw;
    const y = v =>
        yLog
            ? M.top + ph - ((Math.log10(v) - Math.log10(yMin)) / (Math.log10(yMax) - Math.log10(yMin))) * ph
            : M.top + ph - ((v - yMin) / (yMax - yMin)) * ph;
    const parts = [];
    parts.push(`<rect width="${W}" height="${H}" fill="${SURFACE}"/>`);
    parts.push(`<text x="${M.left}" y="20" font-size="13" font-weight="700" fill="${INK}">${title}</text>`);
    for (const t of yTicks) {
        parts.push(`<line x1="${M.left}" x2="${M.left + pw}" y1="${y(t)}" y2="${y(t)}" stroke="${GRID}"/>`);
        parts.push(`<text x="${M.left - 8}" y="${y(t) + 4}" font-size="10.5" fill="${MUTED}" text-anchor="end">${yFmt(t)}</text>`);
    }
    for (const t of xTicks) {
        parts.push(`<text x="${x(t)}" y="${M.top + ph + 18}" font-size="10.5" fill="${MUTED}" text-anchor="middle">${t}</text>`);
    }
    parts.push(`<line x1="${M.left}" x2="${M.left + pw}" y1="${M.top + ph}" y2="${M.top + ph}" stroke="#9aa3b2"/>`);
    parts.push(`<text x="${M.left + pw / 2}" y="${H - 8}" font-size="11" fill="${MUTED}" text-anchor="middle">${xLabel}</text>`);
    parts.push(`<text transform="translate(14 ${M.top + ph / 2}) rotate(-90)" font-size="11" fill="${MUTED}" text-anchor="middle">${yLabel}</text>`);
    for (const r of refs) {
        parts.push(`<line x1="${M.left}" x2="${M.left + pw}" y1="${y(r.value)}" y2="${y(r.value)}" stroke="${MUTED}" stroke-dasharray="4 4"/>`);
        parts.push(`<text x="${M.left + 6}" y="${y(r.value) - 5}" font-size="10.5" fill="${MUTED}">${r.label}</text>`);
    }
    // Labels at the line ends, nudged apart when they would overlap.
    const ends = [];
    for (const s of series) {
        const d = s.points.map((p, i) => `${i ? "L" : "M"}${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join(" ");
        parts.push(`<path d="${d}" fill="none" stroke="${s.color}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>`);
        for (const [i, p] of s.points.entries()) {
            const hollow = s.hollowLast && i === s.points.length - 1;
            parts.push(
                `<circle cx="${x(p[0]).toFixed(1)}" cy="${y(p[1]).toFixed(1)}" r="4" fill="${hollow ? SURFACE : s.color}" stroke="${hollow ? s.color : SURFACE}" stroke-width="2"/>`
            );
        }
        const last = s.points[s.points.length - 1];
        ends.push({ y: y(last[1]), x: x(last[0]), label: s.label, color: s.color });
    }
    ends.sort((a, b) => a.y - b.y);
    for (let i = 1; i < ends.length; i++) {
        if (ends[i].y - ends[i - 1].y < 14) ends[i].y = ends[i - 1].y + 14;
    }
    for (const e of ends) {
        parts.push(`<rect x="${e.x + 8}" y="${e.y - 4}" width="10" height="3" rx="1.5" fill="${e.color}"/>`);
        parts.push(`<text x="${e.x + 22}" y="${e.y + 1}" font-size="11" fill="${INK}">${e.label}</text>`);
    }
    // Legend row under the title (two or more series).
    if (series.length > 1) {
        let lx = M.left;
        for (const s of series) {
            parts.push(`<rect x="${lx}" y="${M.top - 19}" width="12" height="3" rx="1.5" fill="${s.color}"/>`);
            parts.push(`<text x="${lx + 16}" y="${M.top - 14}" font-size="10.5" fill="${MUTED}">${s.label}</text>`);
            lx += 26 + s.label.length * 6;
        }
    }
    return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${H}" font-family="-apple-system, 'Helvetica Neue', Helvetica, Arial, sans-serif">${parts.join("")}</svg>`;
};

const pts = (rows, key, xKey = "rate") => rows.filter(r => r[key] != null).map(r => [r[xKey], r[key]]);
const hollowNote = "hollow dot: the step the run stopped in";

const files = data.files;
fs.writeFileSync(
    path.join(out, "files-latency.svg"),
    chart({
        title: "File delivery: p95 download time per file size (log scale)",
        xLabel: `downloads/s offered (80% 200 KB, 15% 5 MB, 5% 50 MB) · ${hollowNote}`,
        yLabel: "p95",
        xTicks: files.map(r => r.rate),
        yTicks: [20, 50, 100, 200, 500, 1000, 2000, 5000],
        yMax: 6000,
        yLog: true,
        refs: [{ value: 1000, label: "abort at 1 s (small)" }],
        series: [
            { label: "50 MB", color: C.orange, points: pts(files, "p95_large"), hollowLast: true },
            { label: "5 MB", color: C.aqua, points: pts(files, "p95_medium"), hollowLast: true },
            { label: "200 KB", color: C.blue, points: pts(files, "p95_small"), hollowLast: true }
        ]
    })
);
fs.writeFileSync(
    path.join(out, "files-memory.svg"),
    chart({
        title: "File delivery: memory per API process stays flat",
        xLabel: `downloads/s offered · max RSS within each one-minute step · ${hollowNote}`,
        yLabel: "RSS, MB",
        xTicks: files.map(r => r.rate),
        yTicks: [0, 250, 500, 750, 1000],
        yMax: 1000,
        yFmt: v => `${v}`,
        series: [
            { label: "api-1", color: C.blue, points: pts(files, "rss_api-1"), hollowLast: true },
            { label: "api-2", color: C.orange, points: pts(files, "rss_api-2"), hollowLast: true }
        ]
    })
);
const both = r => ({ ...r, cpu: mean([r["cpu_api-1"], r["cpu_api-2"]].filter(v => v != null)) });
fs.writeFileSync(
    path.join(out, "cpu.svg"),
    chart({
        title: "CPU per API process, by ramp step (mean of api-1 and api-2)",
        xLabel: `ramp step (one minute each; the load per step differs by run) · ${hollowNote}`,
        yLabel: "% of one core",
        xTicks: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
        yTicks: [0, 25, 50, 75, 100, 125, 150],
        yMax: 150,
        yFmt: v => `${v}`,
        refs: [{ value: 100, label: "one core" }],
        series: [
            { label: "files", color: C.blue, points: pts(files.map(both), "cpu", "step"), hollowLast: true },
            { label: "read", color: C.orange, points: pts(data.read.map(both), "cpu", "step"), hollowLast: true },
            { label: "mixed", color: C.aqua, points: pts(data.mixed.map(both), "cpu", "step"), hollowLast: true }
        ]
    })
);
fs.writeFileSync(
    path.join(out, "ramps-latency.svg"),
    chart({
        title: "GraphQL ramps: p95 per step",
        xLabel: `requests/s offered · ${hollowNote}`,
        yLabel: "p95",
        xTicks: data.read.map(r => r.rate),
        yTicks: [0, 500, 1000, 1500, 2000],
        yMax: 2000,
        refs: [{ value: 1000, label: "abort at 1 s" }],
        series: [
            { label: "read", color: C.orange, points: pts(data.read, "p95"), hollowLast: true },
            { label: "mixed (90/10)", color: C.aqua, points: pts(data.mixed, "p95"), hollowLast: true }
        ]
    })
);
console.log(`wrote ${fs.readdirSync(out).join(", ")} to report/alpha13/`);
