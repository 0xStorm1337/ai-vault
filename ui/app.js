"use strict";
// Everything shown here can come from an untrusted agent. It is only ever inserted as text.

const TYPES = [["command", "Commands", "Command"], ["edit", "File edits", "File edit"],
  ["read", "Reads and searches", "Read"], ["web", "Web and other", "Web or other"]];
const HOUR = 3600e3, DAY = 24 * HOUR, PAGE = 300;
const $ = (id) => document.getElementById(id);

const ICONS = {
  blocked: "M8 1.8a6.2 6.2 0 1 0 0 12.4A6.2 6.2 0 0 0 8 1.8M3.7 3.7l8.6 8.6",
  warning: "M8 2 1.6 13.2h12.8zM8 6.4v3.2M8 11.5v.1",
  ok: "m3 8.4 3.2 3.2L13 4.8",
  failed: "m4 4 8 8M12 4l-8 8",
  info: "M8 1.8a6.2 6.2 0 1 0 0 12.4A6.2 6.2 0 0 0 8 1.8M8 7.4v3.8M8 4.9V5",
};
const REASONS = {
  unauthorized: "wrong session key", route_not_allowed: "address not on the allowed list",
  unknown_provider: "service not enabled for this session", too_many_connections: "too many connections at once",
  body_too_large: "request too large", proxy_busy: "too much data at once",
};

// ---------------------------------------------------------------- helpers

function el(tag, options = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(options)) {
    if (value === undefined || value === null || value === false) continue;
    if (key === "class") node.className = value;
    else if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else node.setAttribute(key, value === true ? "" : value);
  }
  node.append(...children.flat(Infinity).filter((c) => c !== null && c !== undefined && c !== false));
  return node;
}

function svg(tag, options = {}, ...children) {
  const node = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const [key, value] of Object.entries(options)) {
    if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else node.setAttribute(key, value);
  }
  node.append(...children);
  return node;
}

const icon = (name, tone = "") =>
  svg("svg", { class: `icon ${tone}`, viewBox: "0 0 16 16", "aria-hidden": "true" }, svg("path", { d: ICONS[name] }));
const number = (n) => n < 10000 ? n.toLocaleString("en-US")
  : new Intl.NumberFormat("en-US", { notation: "compact", maximumFractionDigits: 1 }).format(n);
const plural = (n, one, many = one + "s") => `${number(n)} ${n === 1 ? one : many}`;
const clock = (t, seconds) => new Date(t).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: seconds ? "2-digit" : undefined });
const dayName = (t) => {
  const midnight = new Date().setHours(0, 0, 0, 0);
  if (t >= midnight) return "Today";
  if (t >= midnight - DAY) return "Yesterday";
  return new Date(t).toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" });
};
function duration(ms) {
  const minutes = Math.round(ms / 60e3);
  if (ms < 60e3) return `${Math.max(0, Math.round(ms / 1000))} s`;
  return minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}
const project = (s) => (s.dir || "").split("/").filter(Boolean).pop() || s.dir || "Unknown folder";
const COMMANDS = { opencode: "OpenCode", claude: "Claude Code", codex: "Codex", gemini: "Gemini CLI" };
function agent(s) {
  if (s.where === "pull") return "Changes pulled to your Mac";
  const program = (s.cmd || "").split(/[\s]/)[0].split("/").pop();
  return s.agents[0] || COMMANDS[program] || (["", "bash", "zsh", "sh"].includes(program) ? "Shell" : program);
}
const actions = (s) => TYPES.reduce((sum, [type]) => sum + (s.counts[type] || 0), 0);
const lastTime = (s, now) => s.end || (s.state === "running" ? now : s.last);

function showTip(x, y, title, rows) {
  const tip = $("tip");
  tip.replaceChildren(el("div", { class: "quiet" }, title), ...rows.map(([type, label, value]) =>
    el("div", {}, el("span", { class: `key c-${type}` }), el("b", {}, number(value)), label)));
  tip.hidden = false;
  tip.style.left = `${Math.max(8, Math.min(x + 14, innerWidth - tip.offsetWidth - 8))}px`;
  tip.style.top = `${Math.max(8, y - tip.offsetHeight - 12)}px`;
}
const hideTip = () => { $("tip").hidden = true; };

// ---------------------------------------------------------------- data

const given = new URLSearchParams(location.hash.slice(1)).get("key");
if (given) {
  sessionStorage.setItem("key", given);
  history.replaceState(null, "", "#/");
}

let state = null;
let seen = "";
let open = null; // { id, events, offset, filter, search, window, oldest, shown, expanded }
let timer = 0;
let control = false; // the page with the buttons
let protection = false; // the page with the switches

async function ask(path, body) {
  const answer = await fetch(path, {
    method: body ? "POST" : "GET", body: body && JSON.stringify(body),
    headers: { "X-Vault-Key": sessionStorage.getItem("key") || "", ...(body ? { "Content-Type": "application/json" } : {}) },
  });
  if (body && [403, 409].includes(answer.status)) throw Object.assign(new Error((await answer.json()).message || "This did not work."), { status: 409 });
  if (!answer.ok) throw Object.assign(new Error(path), { status: answer.status });
  return answer.json();
}

function stopped(text) {
  $("stopped").textContent = text;
  $("stopped").hidden = !text;
}

async function refresh() {
  clearTimeout(timer);
  try {
    const next = await ask("/api/state");
    let changed = false;
    if (open && !next.locked) changed = await readEvents(open);
    if (open && next.locked) {
      open.events = [];
      open.offset = 0;
      open.calls.clear();
    }
    state = next;
    stopped("");
    const print = JSON.stringify([next.locked, next.sessions, next.machines, next.setup, next.job, next.mismatches]);
    if (print !== seen || changed) {
      seen = print;
      render();
    }
  } catch (error) {
    if (error.status === 401) {
      stopped("This page has expired. Open the ai-vault app again, or run vault-ui.");
      return;
    }
    stopped("ai-vault was closed or updated. Close this page, then open the ai-vault app again or run vault-ui.");
  }
  if (!document.hidden) timer = setTimeout(refresh, busy() ? 700 : protection ? 2000 : 2500);
}
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });

async function readEvents(target) {
  let changed = false;
  for (let more = true; more;) {
    const part = await ask(`/api/session?id=${encodeURIComponent(target.id)}&offset=${target.offset}`).catch((error) => {
      if (error.status === 404) return { events: [], offset: target.offset, more: false };
      throw error;
    });
    for (const event of part.events) addEvent(target, event);
    changed ||= part.events.length > 0;
    target.offset = part.offset;
    more = part.more;
  }
  return changed;
}

function addEvent(target, event) {
  if (event.k === "result") {
    const call = target.calls.get(event.n);
    if (call) { call.ok = event.ok; call.done = true; call.took = event.t - call.t; }
    return;
  }
  const last = target.events[target.events.length - 1];
  if (event.k === "blocked" && last && last.k === "blocked" && last.path === event.path && last.method === event.method && last.reason === event.reason) {
    last.times = (last.times || 1) + 1;
    return;
  }
  event.id = target.events.length;
  if (event.k === "tool") target.calls.set(event.n, event);
  target.events.push(event);
}

// ---------------------------------------------------------------- filters and address

const filters = $("filters");
filters.addEventListener("submit", (e) => e.preventDefault());
filters.addEventListener("change", render);

function rangeStart() {
  const days = Number(filters.range.value);
  if (!days) return 0;
  if (days === 1) return Math.floor(state.now / HOUR) * HOUR - 23 * HOUR;
  const start = new Date(state.now);
  start.setHours(0, 0, 0, 0);
  start.setDate(start.getDate() - days + 1);
  return start.getTime();
}

function fill(select, label, values) {
  const chosen = select.value;
  const list = [...new Set(values)].sort((a, b) => a.localeCompare(b));
  if (chosen && !list.includes(chosen)) list.push(chosen);
  if (select.options.length === list.length + 1 && list.every((v, i) => select.options[i + 1].value === v)) return;
  select.replaceChildren(el("option", { value: "" }, label), ...list.map((v) => el("option", { value: v }, v)));
  select.value = chosen;
}

function chosenSessions() {
  const from = rangeStart();
  return state.sessions.filter((s) => lastTime(s, state.now) >= from
    && (!filters.project.value || project(s) === filters.project.value)
    && (!filters.agent.value || agent(s) === filters.agent.value));
}

function route() {
  hideTip();
  const id = (location.hash.match(/^#\/s\/([0-9a-f-]+)$/) || [])[1];
  open = id ? { id, events: [], calls: new Map(), offset: 0, filter: "all", search: "", window: null, oldest: false, shown: PAGE, expanded: new Set() } : null;
  control = location.hash === "#/control";
  protection = location.hash === "#/protection";
  document.body.classList.toggle("open", Boolean(id));
  $("main").replaceChildren();
  $("main").scrollTop = 0;
  if (state) refresh().then(render);
}
addEventListener("hashchange", route);
addEventListener("resize", () => { if (state) render(); });

// ---------------------------------------------------------------- drawing

function render() {
  if (!state) return;
  $("demo").hidden = !state.demo;
  $("vault").replaceChildren(el("span", { class: `dot ${state.locked ? "" : "running"}` }), !state.setup.vault ? "No vault yet" : state.locked ? "Vault locked" : "Vault unlocked");
  $("to-protection").toggleAttribute("aria-current", protection);
  if (protection) {
    filters.hidden = true;
    document.body.classList.remove("control");
    document.body.classList.add("protection");
    $("to-activity").toggleAttribute("aria-current", false);
    $("to-control").toggleAttribute("aria-current", false);
    $("to-activity").hidden = state.locked;
    drawProtection();
    return;
  }
  document.body.classList.remove("protection");
  const buttons = control || state.locked; // without the log there is nothing else to show
  filters.hidden = buttons;
  document.body.classList.toggle("control", buttons);
  $("to-control").toggleAttribute("aria-current", buttons);
  $("to-activity").toggleAttribute("aria-current", !buttons);
  $("to-activity").hidden = state.locked;
  if (buttons) {
    drawControl();
    return;
  }
  fill(filters.project, "All projects", state.sessions.map(project));
  fill(filters.agent, "All agents", state.sessions.map(agent));
  drawSessions();
  if (open) drawSession();
  else drawOverview();
}

// ---------------------------------------------------------------- buttons

const KEYS = [["anthropic", "Anthropic"], ["openai", "OpenAI"], ["gemini", "Gemini"], ["openrouter", "OpenRouter"], ["ollama", "Ollama Cloud"], ["github", "GitHub"]];
const BASE = "vault-base", MAC = "vault-base-macos"; // the machine that a command needs
const AGENTS = [["In a project's own machine", [
  ["opencode", "Start an agent", "oc", "OpenCode works in a project folder you choose. Its changes reach the folder at once.", BASE],
  ["opencode-copy", "Start on a copy", "oc --copy", "For projects you do not trust. The agent gets a copy, and your folder stays untouched.", BASE],
  ["pull", "Get changes from a copy", "vault-pull", "Brings the agent's changes to a separate folder, so you can look at them first.", BASE],
  ["pull-apply", "Apply pulled changes", "vault-pull --apply", "Puts the changes you looked at into your project.", "vault"],
  ["shell", "Open a Linux shell", "vault", "A normal command line in the project's machine.", BASE],
]], ["In a throwaway machine", [
  ["tmp", "Agent without files", "ai-tmp", "Sees nothing on your Mac. The machine is deleted when you quit."],
  ["tmp-live", "Agent in a folder", "ai-tmp .", "Can change one folder you choose, and nothing else."],
  ["tmp-copy", "Agent on a copy", "ai-tmp --copy", "Works on a copy of a folder and shows the changes at the end."],
  ["tmp-apply", "Agent on a copy, then apply", "ai-tmp --copy --apply", "The same, and safe changes go back to your folder at the end."],
  ["tmp-shell", "Open a throwaway shell", "ai-tmp shell", "A normal command line that sees nothing on your Mac."],
]]];
const MORE = [
  ["second", "Second agent, same project", "oc --name", "Starts another machine for a project, with a name you choose.", BASE],
  ["shared", "Agent in the shared machine", "oc --shared", "Uses one machine for several projects.", BASE],
  ["github", "Agent with a GitHub repository", "oc --github", "Can read issues, pull requests and actions of one repository. Needs a GitHub key.", BASE],
  ["once", "Shell, then lock", "vault-once", "Locks the vault when you leave the shell.", BASE],
  ["refresh-copy", "Replace the copy", "vault --refresh-copy", "Copies your folder again. The agent's old copy is kept in the machine.", BASE],
  ["rebind", "Switch from copy to folder", "vault --rebind", "Lets the machine change your real folder from now on.", BASE],
  ["excludes", "Files that are never copied", "vault-copy-excludes", "Lists the secrets and settings that stay on your Mac."],
  ["macos-base", "Set up a macOS machine", "vault-init-base --os macos", "Experimental. A large download, with some steps by hand.", "vault"],
  ["macos", "Open a macOS machine", "vault --os macos --no-proxy", "Experimental. Works on a copy of a project.", MAC],
  ["macos-pull", "Get changes from macOS", "vault-pull --os macos", "Experimental. Brings changes to a separate folder.", MAC],
];
const busy = () => Boolean(state && state.job && ["asking", "running"].includes(state.job.state));
let refused = "";
let dismissed = 0;

async function act(action, target = "") {
  refused = "";
  try {
    await ask("/api/action", { action, target });
  } catch (error) {
    refused = error.status === 409 ? error.message : "ai-vault is not running. Open the ai-vault app again.";
  }
  seen = "";
  await refresh();
}

function button(label, action, target = "", { main, danger, off, about } = {}) {
  return el("button", { type: "button", class: `button ${main ? "primary" : ""} ${danger ? "danger" : ""}`, "data-focus": `${action} ${target}`, "aria-label": about && `${label}: ${about}`,
    disabled: busy() || off || state.demo, onclick: () => act(action, target) }, label);
}

function step(position, done, title, text, ...buttons) {
  return el("li", { class: `step ${done ? "done" : ""}` }, el("span", { class: "mark" }, done ? icon("ok") : String(position)),
    el("div", { class: "words" }, el("h3", {}, title), el("p", { class: "quiet" }, text)), el("div", { class: "buttons" }, buttons));
}

function jobCard() {
  if (refused) return el("div", { class: "note", role: "alert" }, icon("warning", "warning"), el("div", {}, refused));
  const job = state.job;
  if (!job || job.id === dismissed) return "";
  const text = { asking: "Answer the macOS window that just opened. It may be behind this one.", running: "Working. You can leave this page open." }[job.state] || job.message;
  const mark = busy() ? el("span", { class: "dot running" }) : job.state === "done" ? icon("ok") : icon("warning", "warning");
  return el("div", { class: "card job", role: "status" },
    el("div", { class: "line" }, mark, el("b", {}, text), job.state === "asking" ? button2("Cancel", () => act("cancel"))
      : busy() ? null : button2("Close", () => { dismissed = job.id; render(); })),
    job.lines.length && job.state !== "done" ? el("pre", { class: "mono", tabindex: "0", "aria-label": "Output" }, job.lines.slice(-40).join("\n")) : null);
}
const button2 = (label, onclick) => el("button", { type: "button", class: "button", "data-focus": label, onclick }, label);

let moreOpen = false;

function choices(entries) {
  const has = (needs) => !needs || (needs === "vault" ? !state.locked : (state.machines || []).some((vm) => vm.name === needs));
  const missing = { vault: "Unlock the vault first", [BASE]: "Set up the first machine first", [MAC]: "Set up a macOS machine first" };
  return el("div", { class: "choices" }, entries.map(([name, label, command, text, needs]) => el("div", { class: "card choice" },
    el("h3", {}, label), el("p", { class: "quiet" }, text), has(needs) ? null : el("p", { class: "quiet needs" }, missing[state.setup.vault && state.locked ? "vault" : needs]),
    el("div", { class: "line" }, el("code", { class: "mono quiet" }, command),
      button("Start", "terminal", name, { main: name === "opencode" && has(needs) && Object.values(state.setup.keys).some(Boolean), off: !has(needs), about: label })))));
}

function drawControl() {
  const { vault, keys } = state.setup, unlocked = !state.locked, list = state.machines || [];
  const base = list.some((vm) => vm.name === "vault-base"), anyKey = KEYS.some(([name]) => keys[name]);
  const ready = vault && unlocked && base && anyKey, next = !vault ? 1 : !unlocked ? 2 : !base ? 3 : !anyKey ? 4 : 0;
  const main = $("main"), focused = document.activeElement && document.activeElement.getAttribute("data-focus"), had = main.contains(document.activeElement);
  main.replaceChildren(
    el("h1", {}, ready ? "Controls" : vault && !unlocked ? "Your vault is locked" : "Set up ai-vault"),
    state.demo ? el("p", { class: "quiet" }, "This is sample data, so the buttons are off.") : "",
    jobCard(),
    el("section", {}, el("h2", {}, "Vault"), el("ol", { class: "card steps" },
      step(1, vault, "Create your vault", vault ? "Your encrypted vault exists on this Mac." : "An encrypted disk on this Mac that holds your virtual machines. You choose its passphrase in a macOS window.",
        vault ? null : button("Create your vault", "create", "", { main: true })),
      step(2, unlocked, "Unlock it", unlocked ? "The vault is open. Lock it when you are done: this stops all machines." : "macOS asks for your passphrase. Your machines and the activity log are then available.",
        unlocked ? button("Lock it", "lock") : button("Unlock it", "unlock", "", { main: next === 2, off: !vault })),
      step(3, base, "Set up the first virtual machine", base ? "The base machine is ready. Each project gets its own copy of it." : vault && !unlocked ? "Unlock the vault to see your machines." : "Downloads Ubuntu and developer tools. This can take several minutes.",
        base ? [button("Update", "upgrade"), button("Set up again", "setup-vm")] : button("Set it up", "setup-vm", "", { main: next === 3, off: !unlocked })),
      step(4, anyKey, "Add an API key", "Keys stay in your macOS Keychain. Virtual machines only get a temporary pass.")),
      el("ul", { class: "card list keys" }, KEYS.map(([name, label]) => el("li", {}, el("span", { class: "name" }, label),
        el("span", { class: "quiet" }, keys[name] ? "Saved" : "No key"),
        el("span", { class: "buttons" }, keys[name] ? [button("Replace", "key-set", name), button("Remove", "key-remove", name, { danger: true })]
          : button("Add key", "key-set", name, { main: next === 4 && name === "anthropic" })))))),
    unlocked && list.length ? machines(true) : "",
    logSettings(),
    el("section", {}, el("h2", {}, "Agents"), el("p", { class: "quiet" }, "You talk to agents in Terminal, so these buttons open a Terminal window. You do not have to type a command."),
      AGENTS.map(([title, entries]) => [el("h3", { class: "group" }, title), choices(entries)]),
      el("details", { class: "more", open: moreOpen, ontoggle: (e) => { moreOpen = e.target.open; } }, el("summary", { "data-focus": "more" }, "More commands"), choices(MORE))));
  if (had && focused) [...main.querySelectorAll("[data-focus]")].find((node) => node.getAttribute("data-focus") === focused)?.focus();
  const output = main.querySelector(".job pre");
  if (output) output.scrollTop = output.scrollHeight;
}

function logSettings() {
  const logs = state.setup.logs, row = (name, value, ...buttons) => el("li", {}, el("span", { class: "name" }, name), el("span", { class: "quiet" }, value), el("span", { class: "buttons" }, buttons));
  if (!logs) return el("section", {}, el("h2", {}, "Activity log"), el("p", { class: "note", role: "alert" }, icon("warning", "warning"), "The settings file is damaged, so nothing is recorded or deleted. Run vault-logs in Terminal to see which file it is."));
  const words = (days) => !days ? "Forever" : days === 1 ? "1 day" : `${days} days`, off = state.locked;
  return el("section", {}, el("h2", {}, "Activity log"), el("p", { class: "quiet" }, "The log is in your encrypted vault. It lists commands, file names and web addresses. Known keys are hidden, but an unusual secret in a command can stay visible."),
    el("ul", { class: "card list keys logs" },
      row("Record sessions", logs.on ? "On" : "Off: new sessions are not listed", logs.on ? button("Turn off", "log", "off", { about: "activity log" }) : button("Turn on", "log", "on", { main: true, about: "activity log" })),
      row("Keep logs", words(logs.keep), [1, 7, 30, null].filter((days) => days !== logs.keep).map((days) => button(words(days), "log-keep", String(days || "forever"), { about: "keep logs" }))),
      logs.keep ? row("Old logs", "Deleted when a session starts", button("Preview", "log-preview", "old", { off, about: "old logs" }), button("Delete now", "log-clean", "old", { off, danger: true, about: "old logs" })) : null,
      row("All logs", "Running sessions are kept", button("Preview", "log-preview", "all", { off, about: "all logs" }), button("Delete all", "log-clean", "all", { off, danger: true, about: "all logs" }))));
}

const logNote = () => state.setup.logs && state.setup.logs.on ? "" : el("p", { class: "note" }, icon("info"), el("span", {}, "New sessions are not recorded. You can change this on the ", el("a", { href: "#/control" }, "Controls"), " page."));

function problems(s) {
  const found = [];
  if (s.counts.git) found.push(["warning", "Git settings that can run programs were changed"]);
  if (s.counts.blocked) found.push(["blocked", plural(s.counts.blocked, "blocked request")]);
  if (s.notes.some((n) => n.startsWith("limit:") && n !== "limit:file" && n !== "limit:blocked")) found.push(["warning", "Too much activity: the log is not complete"]);
  return found;
}

function drawSessions() {
  const nodes = [];
  let day = "";
  for (const s of chosenSessions().sort((a, b) => b.last - a.last)) {
    if (dayName(s.last) !== day) nodes.push(el("h2", {}, day = dayName(s.last)));
    const total = actions(s);
    nodes.push(el("a", { class: "session", href: `#/s/${s.id}`, "aria-current": open && open.id === s.id ? "page" : null },
      el("div", { class: "line" }, el("span", { class: `dot ${s.state}` }), el("span", { class: "name" }, project(s)), el("span", { class: "when", title: `Last action. Started ${dayName(s.start)}, ${clock(s.start)}` }, clock(s.last))),
      el("div", { class: "detail" }, [agent(s), s.state === "running" ? "running" : s.state === "interrupted" ? "end not recorded" : s.where !== "pull" && duration(s.end - s.start),
        s.where === "pull" ? plural(s.counts.file || 0, "file") : total ? plural(total, "action") : null].filter(Boolean).join(" · "),
      problems(s).map(([name, text]) => el("div", { class: "alert" }, icon(name, name === "blocked" ? "critical" : "warning"), text)))));
  }
  if (!nodes.length) nodes.push(el("p", { class: "empty", style: null }, "No sessions in this selection."));
  const nav = $("sessions"), top = nav.scrollTop, focused = document.activeElement && document.activeElement.getAttribute("href");
  const had = nav.contains(document.activeElement);
  nav.replaceChildren(...nodes);
  nav.scrollTop = top;
  if (had) [...nav.querySelectorAll("a")].find((a) => a.getAttribute("href") === focused)?.focus();
}

const tile = (label, value, sub, mark) => el("div", { class: "card tile" },
  el("div", { class: "label" }, mark, label), el("div", { class: "value" }, value), el("div", { class: "sub" }, sub || "\u00a0"));

function drawOverview() {
  const main = $("main"), sessions = chosenSessions(), agents = sessions.filter((s) => s.where !== "pull");
  if (!state.sessions.length) {
    main.replaceChildren(el("h1", {}, "No activity yet"), logNote(), el("p", { class: "empty" }, "Start an agent on the ", el("a", { href: "#/control" }, "Controls"), " page. It appears here while it works."), machines());
    return;
  }
  const sum = (pick) => sessions.reduce((total, s) => total + pick(s), 0);
  const buckets = bucketize(sessions);
  const running = agents.filter((s) => s.state === "running").length, blocked = sum((s) => s.counts.blocked || 0);
  const warned = sessions.flatMap((s) => problems(s).map((p) => [s, ...p]));
  main.replaceChildren(
    el("h1", {}, "What your agents did"), logNote(),
    el("div", { class: "tiles" },
      tile("Running now", number(running), plural(agents.length, "session") + " in this period", running ? el("span", { class: "dot running" }) : null),
      tile("Actions", number(buckets.reduce((n, b) => n + b.total, 0)), "commands, edits, reads, web"),
      tile("Blocked requests", number(blocked), blocked ? "stopped by the proxy" : "nothing was stopped", blocked ? icon("blocked", "critical") : null),
      tile("Files changed", number(sum((s) => s.where === "pull" ? 0 : s.counts.file || 0)), "in folders on your Mac"),
      tile("AI tokens", number(sum((s) => s.tokens.in + s.tokens.out)), `${number(sum((s) => s.tokens.out))} written by the AI`)),
    el("section", {}, el("h2", {}, "Actions over time"), el("div", { class: "card" }, columns(buckets))),
    warned.length ? el("section", {}, el("h2", {}, "Worth a look"), el("ul", { class: "card list" }, warned.slice(0, 12).map(([s, name, text]) =>
      el("li", {}, el("a", { href: `#/s/${s.id}` }, icon(name, name === "blocked" ? "critical" : "warning"), el("span", {}, text, el("span", { class: "quiet" }, ` in ${project(s)}, ${agent(s)}`)),
        el("span", { class: "when" }, `${dayName(s.start)} ${clock(s.start)}`)))))) : "",
    machines());
}

function bucketize(sessions) {
  const days = Number(filters.range.value), now = state.now;
  const byHour = days === 1;
  let from = rangeStart();
  if (!days) {
    const first = new Date(Math.min(now, ...sessions.map((s) => s.start)));
    first.setHours(0, 0, 0, 0);
    from = first.getTime();
  }
  // Calendar days: with a clock change, a day has 23 or 25 hours.
  const step = byHour ? 1 : Math.max(1, Math.ceil((now - from) / DAY / 45));
  const buckets = [];
  for (let t = from; t <= now;) {
    const next = new Date(t);
    if (byHour) next.setTime(t + HOUR);
    else next.setDate(next.getDate() + step);
    buckets.push({ from: t, to: next.getTime(), total: 0, byHour, step, command: 0, edit: 0, read: 0, web: 0 });
    t = next.getTime();
  }
  for (const s of sessions) {
    for (const [hour, counts] of Object.entries(s.hours)) {
      const bucket = buckets.find((b) => Number(hour) >= b.from && Number(hour) < b.to);
      if (!bucket) continue;
      for (const [type] of TYPES) { bucket[type] += counts[type] || 0; bucket.total += counts[type] || 0; }
    }
  }
  return buckets;
}

const bucketName = (b) => b.byHour ? `${clock(b.from)} to ${clock(b.to)}`
  : b.step > 1 ? `${dayName(b.from)} to ${dayName(b.to - HOUR)}` : dayName(b.from);
const legend = (types) => el("div", { class: "legend" }, types.map(([type, label]) => el("span", {}, el("i", { class: `swatch c-${type}` }), label)));

function niceMax(value) {
  if (value <= 4) return 4;
  const power = 10 ** Math.floor(Math.log10(value));
  return [1, 2, 4, 6, 8, 10].map((m) => m * power).find((m) => m >= value && Number.isInteger(m / 2));
}

function width() {
  return Math.max(280, Math.min(1100, $("main").clientWidth - (innerWidth > 860 ? 52 : 32)) - 34);
}

function columns(buckets) {
  const w = width(), h = 210, left = 40, bottom = 24, top = 8, plot = h - bottom - top;
  const max = niceMax(Math.max(...buckets.map((b) => b.total)));
  const slot = (w - left) / buckets.length, bar = Math.min(24, Math.max(3, slot * .62));
  const chart = svg("svg", { class: "chart", viewBox: `0 0 ${w} ${h}`, height: h, role: "img", "aria-label": "Actions over time, split by type. The same numbers are in the table below." });
  for (const share of [0, .5, 1]) {
    const y = top + plot * (1 - share);
    chart.append(svg("line", { class: share ? "grid" : "axis", x1: left, x2: w, y1: y, y2: y }), svg("text", { x: left - 8, y: y + 4, "text-anchor": "end" }, number(max * share)));
  }
  const every = Math.ceil(buckets.length / Math.max(2, Math.floor((w - left) / 78)));
  buckets.forEach((b, i) => {
    const x = left + slot * i + (slot - bar) / 2;
    let y = top + plot;
    const present = TYPES.filter(([type]) => b[type]);
    present.forEach(([type], position) => {
      const size = b[type] / max * plot, drawn = Math.max(1, size - (position ? 2 : 0)), last = position === present.length - 1;
      const r = last ? Math.min(4, drawn, bar / 2) : 0, base = y - (position ? 2 : 0), head = base - drawn;
      chart.append(svg("path", { class: `c-${type}`, d: `M${x} ${base}V${head + r}q0 ${-r} ${r} ${-r}h${bar - 2 * r}q${r} 0 ${r} ${r}V${base}z` }));
      y -= size;
    });
    if (i % every === 0) chart.append(svg("text", { x: left + slot * (i + .5), y: h - 6, "text-anchor": "middle" }, b.byHour ? clock(b.from) : new Date(b.from).toLocaleDateString([], { day: "numeric", month: "short" })));
    const rows = TYPES.map(([type, label]) => [type, label, b[type]]);
    chart.append(svg("rect", { class: "hit", x: left + slot * i, y: top, width: slot, height: plot, onpointermove: (e) => showTip(e.clientX, e.clientY, bucketName(b), rows), onpointerleave: hideTip }));
  });
  return [legend(TYPES), chart, el("details", { class: "data" }, el("summary", {}, "Show as table"), el("div", { class: "scroll" }, el("table", {},
    el("tr", {}, el("th", {}, "Time"), TYPES.map(([, label]) => el("th", { class: "n" }, label))),
    buckets.filter((b) => b.total).reverse().map((b) => el("tr", {}, el("td", {}, bucketName(b)), TYPES.map(([type]) => el("td", { class: "n" }, number(b[type]))))))))];
}

function machines(withButtons) {
  const list = state.machines, size = (bytes) => bytes ? `${Math.round(bytes / 2 ** 30)} GB` : "";
  const running = (vm) => vm.status === "Running", broken = (vm) => vm.status === "Broken", base = (vm) => ["vault-base", "vault-base-macos"].includes(vm.name);
  return el("section", {}, el("div", { class: "head" }, el("h2", {}, "Virtual machines"),
    withButtons && list && list.some(running) ? button("Stop all", "stop-all") : null),
  el("div", { class: "card scroll" }, !list ? el("p", { class: "quiet" }, "The list is not available: Lima is not installed or did not answer.")
    : !list.length ? el("p", { class: "quiet" }, "No virtual machines yet.")
      : el("table", {}, el("tr", {}, ["Name", "State", "CPUs", "Memory", "Disk limit", "Folder it can change on your Mac", ...(withButtons ? [""] : [])].map((h) => el("th", {}, h))),
        list.map((vm) => el("tr", {}, el("td", { class: "mono" }, vm.name || ""), el("td", {}, el("span", { class: "pill" }, el("span", { class: `dot ${running(vm) ? "running" : broken(vm) ? "interrupted" : ""}` }), vm.status || "Unknown")),
          el("td", {}, String(vm.cpus || "")), el("td", {}, size(vm.memory)), el("td", {}, size(vm.disk)), el("td", { class: vm.mount ? "mono" : "quiet" }, vm.mount || "None"),
          withButtons ? el("td", {}, el("div", { class: "buttons" }, running(vm) ? button("Stop", "stop", vm.name) : null, broken(vm) ? button("Repair", "repair", vm.name) : null, base(vm) ? null : button("Delete", "delete", vm.name, { danger: true }))) : null)))),
  withButtons && list && list.some(broken) ? el("p", { class: "quiet" }, "Broken means that a machine no longer answers, for example because the AIVault disk was ejected in Finder while it was running. Repair force-stops it so that it can start again. It does not delete its files.") : null);
}

// ---------------------------------------------------------------- one session

const group = (e) => e.k === "tool" ? (["command", "edit", "read"].includes(e.type) ? e.type : "web") : e.k === "api" ? "web" : e.k;
const mode = { live: "Live folder: changes reach your Mac at once", copy: "Copy: your folder stays untouched", none: "No access to your files" };

function notes(s) {
  const list = [];
  if (s.where !== "pull") {
    if (!s.proxy) list.push(["info", "Started with --no-proxy. The AI traffic did not pass through your Mac, so commands and edits are not visible here."]);
    else if (!s.notes.includes("proxy")) list.push(["warning", "The proxy did not start, so commands and edits are not visible here."]);
    else if (!(s.providers || []).some((p) => ["anthropic", "openai", "gemini", "openrouter", "ollama"].includes(p))) list.push(["info", "No AI key was active in this session. Commands and edits of an agent with its own sign-in are not visible here."]);
  }
  if (s.counts.unread) list.push(["warning", `${plural(s.counts.unread, "AI answer")} could not be read completely. Some actions may be missing.`]);
  if (s.notes.includes("nofiles")) list.push(["info", "The folder has too many files to compare, so changed files are not listed."]);
  if (s.notes.some((n) => n.startsWith("limit:"))) list.push(["warning", "This session produced more events than the log keeps. Some are only counted, not listed."]);
  if (s.state === "interrupted") list.push(["info", "The end was not recorded, for example because the Terminal window was closed. Changed files are not listed."]);
  return list.map(([name, text]) => el("p", { class: "note" }, icon(name, name === "warning" ? "warning" : ""), text));
}

function drawSession() {
  const main = $("main"), s = state.sessions.find((x) => x.id === open.id);
  if (!s) {
    main.replaceChildren(el("h1", {}, "Session not found"), el("p", { class: "empty" }, "Its log was removed. ", el("a", { href: "#/" }, "Show all sessions")));
    return;
  }
  const typed = document.activeElement && document.activeElement.id === "search" ? document.activeElement.selectionStart : null;
  const focused = main.contains(document.activeElement) ? document.activeElement.dataset.focus : null;
  const top = main.scrollTop, until = lastTime(s, state.now);
  const label = { running: "Running", ended: s.status ? `Ended with error code ${s.status}` : "Ended", interrupted: "End not recorded" }[s.state];
  const fact = (name, value, mono) => value ? el("div", {}, el("dt", {}, name), el("dd", { class: mono ? "mono" : null }, value)) : null;
  main.replaceChildren(
    el("a", { class: "back", href: "#/" }, "Back to all sessions"),
    el("div", { class: "head" }, el("h1", {}, project(s)), el("span", { class: "pill" }, el("span", { class: `dot ${s.state}` }), label)),
    el("dl", { class: "facts" },
      fact("Agent", agent(s)), fact("When", `${dayName(s.start)}, ${clock(s.start)}${s.state === "running" ? "" : ` to ${clock(until)}`} (${duration(until - s.start)})`),
      fact("Folder access", s.where === "pull" ? "Copied into a review folder on your Mac" : mode[s.mode]), fact("Folder", s.dir, true),
      fact("Machine", s.where === "tmp" ? "Throwaway microVM, deleted on exit" : s.vm, s.where !== "tmp"), fact("Started with", s.cmd, true),
      fact("AI model", s.models.join(", ")), fact("AI tokens", s.counts.model ? `${number(s.tokens.in)} read, ${number(s.tokens.out)} written` : "")),
    ...notes(s),
    ...(open.events.some((e) => LANES.some(([type]) => type === group(e))) ? [el("section", {}, el("h2", {}, "When it worked"), el("div", { class: "card" }, lanes(s, until)))] : []),
    el("section", {}, el("h2", {}, "What it did"), toolbar(s), eventList()));
  main.scrollTop = top;
  if (typed !== null) { $("search").focus(); $("search").setSelectionRange(typed, typed); }
  else if (focused) [...main.querySelectorAll("[data-focus]")].find((n) => n.dataset.focus === focused)?.focus();
}

const LANES = [...TYPES.map(([type, label]) => [type, label]), ["blocked", "Blocked"]];

function lanes(s, until) {
  const w = width(), left = w < 500 ? 86 : 140, row = 30, h = LANES.length * row + 26, plot = w - left;
  const count = Math.max(10, Math.floor(plot / 9)), span = Math.max(60e3, until - s.start), step = span / count;
  const bins = Array.from({ length: count }, (_, i) => ({ from: s.start + i * step, to: s.start + (i + 1) * step }));
  let max = 1;
  for (const event of open.events) {
    const type = group(event);
    if (!LANES.some(([lane]) => lane === type)) continue;
    const bin = bins[Math.max(0, Math.min(count - 1, Math.floor((event.t - s.start) / step)))];
    bin[type] = (bin[type] || 0) + (event.times || 1);
    if (type !== "blocked") max = Math.max(max, bin[type]);
  }
  const pick = (bin) => { open.window = open.window && open.window.from === bin.from ? null : { from: bin.from, to: bin.to }; open.shown = PAGE; render(); };
  let cursor = open.window ? bins.findIndex((b) => b.from >= open.window.from - 1) : -1;
  const hits = [];
  const tipFor = (bin, x, y) => showTip(x, y, `${clock(bin.from, true)} to ${clock(bin.to, true)}`, LANES.filter(([type]) => bin[type]).map(([type, label]) => [type, label, bin[type]]));
  const chart = svg("svg", { class: "chart", viewBox: `0 0 ${w} ${h}`, height: h, role: "group", tabindex: "0", "data-focus": "lanes",
    "aria-label": "Activity by type over the session. Left and right arrow keys move, Enter shows only that moment in the list below.",
    onkeydown: (e) => {
      if (e.key === "ArrowRight" || e.key === "ArrowLeft") {
        hits[cursor]?.classList.remove("on");
        cursor = Math.max(0, Math.min(count - 1, cursor + (e.key === "ArrowRight" ? 1 : -1)));
        hits[cursor].classList.add("on");
        const box = hits[cursor].getBoundingClientRect();
        tipFor(bins[cursor], box.x, box.y);
        e.preventDefault();
      } else if (e.key === "Enter" && cursor >= 0) pick(bins[cursor]);
    }, onblur: hideTip });
  LANES.forEach(([type, label], i) => {
    const base = (i + 1) * row;
    chart.append(svg("text", { x: 0, y: base - 8 }, w < 500 ? { edit: "Edits" }[type] || label.split(" ")[0] : label), svg("line", { class: "grid", x1: left, x2: w, y1: base, y2: base }));
    bins.forEach((bin, n) => {
      if (!bin[type]) return;
      const size = Math.max(4, Math.min(1, bin[type] / max) * (row - 8)), x = left + n * plot / count + 1, bar = Math.min(8, plot / count - 2), r = Math.min(3, size / 2, bar / 2);
      chart.append(svg("path", { class: `c-${type}`, d: `M${x} ${base}V${base - size + r}q0 ${-r} ${r} ${-r}h${bar - 2 * r}q${r} 0 ${r} ${r}V${base}z` }));
    });
  });
  const ticks = w < 500 ? 2 : 5;
  for (let i = 0; i <= ticks; i++) chart.append(svg("text", { x: left + plot * i / ticks, y: h - 6, "text-anchor": i === 0 ? "start" : i === ticks ? "end" : "middle" }, clock(s.start + span * i / ticks, span < 5 * 60e3)));
  bins.forEach((bin, n) => {
    const chosen = open.window && open.window.from < bin.to - 1 && open.window.to > bin.from + 1;
    const hit = svg("rect", { class: `hit${chosen ? " on" : ""}`, x: left + n * plot / count, y: 0, width: plot / count, height: LANES.length * row,
      onpointermove: (e) => tipFor(bin, e.clientX, e.clientY), onpointerleave: hideTip, onclick: () => pick(bin) });
    hits.push(hit);
    chart.append(hit);
  });
  return [chart, el("p", { class: "quiet" }, "Taller means more actions in that moment. Click a moment to see only its actions below.")];
}

function toolbar(s) {
  const amount = (type) => open.events.reduce((n, e) => n + (group(e) === type ? e.times || 1 : 0), 0);
  const chips = [["all", "All"], ...LANES, ["file", s.where === "pull" ? "Files" : "Changed files on your Mac"], ["model", "AI calls"]];
  return el("div", { class: "tools" },
    chips.filter(([type]) => type === "all" || amount(type)).map(([type, label]) => el("button", { class: "chip", type: "button", "data-focus": `chip-${type}`, "aria-pressed": String(open.filter === type),
      onclick: () => { open.filter = type; open.shown = PAGE; render(); } }, label, type === "all" ? "" : el("span", { class: "count" }, ` ${number(amount(type))}`))),
    open.window ? el("button", { class: "chip", type: "button", "aria-pressed": "true", onclick: () => { open.window = null; render(); } }, `${clock(open.window.from, true)} to ${clock(open.window.to, true)}  ×`) : null,
    searchBox(),
    el("button", { class: "chip", type: "button", "data-focus": "order", onclick: () => { open.oldest = !open.oldest; render(); } }, open.oldest ? "Oldest first" : "Newest first"));
}

function searchBox() {
  const box = el("input", { type: "search", id: "search", placeholder: "Search commands and files", "aria-label": "Search commands and files", oninput: (e) => { open.search = e.target.value; open.shown = PAGE; render(); } });
  box.value = open.search;
  return box;
}

function describe(e) {
  switch (e.k) {
    case "tool": {
      const type = TYPES.find(([t]) => t === group(e));
      const state = e.done ? (e.ok === false ? [icon("failed", "critical"), "Failed"] : [icon("ok"), e.ok ? "Done" : "Answered"]) : ["No result yet"];
      return { type: type[0], kind: type[0] === "web" && e.type !== "web" ? "Other" : type[2], text: e.text || e.name, state, facts: [["Tool", e.name], ["Asked by", e.agent], ["Result", e.done ? `after ${duration(e.took)}` : "none seen"]] };
    }
    case "api": return { type: "web", kind: "Service", text: `${e.service}  ${e.method} ${e.path}`, state: [`Answer ${e.status}`], facts: [["Duration", duration(e.ms)]] };
    case "blocked": return { mark: icon("blocked", "critical"), kind: "Blocked", text: [e.method, e.path].filter(Boolean).join(" ") || "Connection", state: [e.times ? `${number(e.times)} times` : ""], facts: [["Why", REASONS[e.reason] || String(e.reason).replace(/_/g, " ").replace("provider not configured:", "no key saved for ")]] };
    case "file": return { mark: el("span", { class: "swatch" }), kind: { added: "New file", changed: "Changed file", deleted: "Deleted file", touched: "Touched file" }[e.change] || "File", text: e.path, state: [], facts: e.change === "touched" ? [["Note", "Written to, but its size and date are the same as before"]] : [] };
    case "git": return { mark: icon("warning", "warning"), kind: "Git warning", text: `${plural(e.total, "Git file")} changed that can run programs on your Mac`, state: [], facts: [["Files", e.files.join("\n")], ["What to do", "Check these files before you use Git in this folder."]] };
    case "model": return { mark: el("span", { class: "swatch" }), kind: "AI call", text: e.model || e.provider, state: [e.status === 200 ? duration(e.ms) : `Answer ${e.status}`], facts: [["Provider", e.provider], ["Tokens", `${number(e.in || 0)} read (${number(e.cached || 0)} from cache), ${number(e.out || 0)} written`]] };
    case "start": return { plain: "Session started" };
    case "end": return { plain: e.status ? `Session ended with error code ${e.status}` : "Session ended" };
    case "limit": return { plain: e.missing ? `${number(e.missing)} more events of this kind are not listed (${e.what})` : `Limit reached: no more events of this kind are listed (${e.what})` };
    default: return null;
  }
}

function eventList() {
  const words = open.search.trim().toLowerCase();
  let list = open.events.filter((e) => {
    if (open.filter === "all" ? e.k === "model" : group(e) !== open.filter) return false;
    if (open.window && (e.t < open.window.from || e.t >= open.window.to)) return false;
    return !words || [e.text, e.name, e.path, e.service, e.model].some((v) => v && String(v).toLowerCase().includes(words));
  }).map((e) => [e, describe(e)]).filter(([, d]) => d);
  list.sort((a, b) => a[0].t - b[0].t || a[0].id - b[0].id);
  if (!open.oldest) list.reverse();
  const hidden = list.length - open.shown;
  list = list.slice(0, open.shown);
  if (!list.length) return el("p", { class: "card quiet" }, words || open.window || open.filter !== "all" ? "Nothing matches this selection." : "Nothing recorded yet.");
  return el("div", { class: "card events" }, list.map(([e, d]) => {
    const time = el("span", { class: "time", title: new Date(e.t).toLocaleString() }, clock(e.t, true));
    if (d.plain) return el("div", { class: "event mark" }, el("div", { class: "row" }, time, el("span"), el("span", {}, d.plain)));
    const expanded = open.expanded.has(e.id);
    return el("div", { class: "event" },
      el("button", { type: "button", "aria-expanded": String(expanded), "data-focus": `event-${e.id}`, onclick: () => { expanded ? open.expanded.delete(e.id) : open.expanded.add(e.id); render(); } },
        time, el("span", { class: "kind" }, d.mark || el("span", { class: `swatch c-${d.type}` }), d.kind), el("span", { class: "text mono" }, d.text), el("span", { class: "state" }, d.state)),
      expanded ? el("div", { class: "more" }, e.k === "git" ? null : el("pre", {}, d.text), d.facts.filter(([, v]) => v).map(([k, v]) => el("div", {}, el("span", { class: "quiet" }, `${k}: `), v))) : null);
  }), hidden > 0 ? el("button", { class: "older", type: "button", onclick: () => { open.shown += PAGE; render(); } }, `Show ${number(Math.min(hidden, PAGE))} more of ${number(hidden)}`) : null);
}

// ---------------------------------------------------------------- protection

const PROTECTIONS = [
  { name: "network_isolation", title: "Network isolation",
    text: "The machine can only use the AI services and APIs you allow in ai-vault. Your Mac blocks everything else, also your local network. When you turn it off, running agents get web access.",
    on: "Only ai-proxy: AI services with a saved key, and services you allow with --github or --service",
    off: "Web access: pages, npm, pip and Git over HTTPS. Not Git over SSH, ping or your local network",
    cost: "npm install, pip, git clone and web pages stop working in the machine" },
  { name: "live_mount_guard", title: "Live-mount guard",
    text: "Checks your project folder about every second while an agent can change it. If a Git hook or Git setting changes, the machine is stopped.",
    on: "Stops the session on a change, and stops the machine when the last session ends",
    off: "Only a warning after the session",
    cost: "git push -u, git config and installing hooks also end the session" },
];

const toggle = (name, title, active, partial) => el("button", { type: "button", class: `switch ${partial ? "partial" : ""}`, role: "switch", "aria-checked": String(active),
  "aria-label": title, "data-focus": name, disabled: busy() || state.demo, onclick: () => act("protect", `${name}:${active ? "off" : "on"}`) }, el("span", { class: "knob" }));

function drawProtection() {
  const main = $("main"), on = state.setup.protection, focused = document.activeElement && document.activeElement.getAttribute("data-focus"), had = main.contains(document.activeElement);
  const failed = refused || (state.job && ["protect", "stop", "stop-tmp"].includes(state.job.action) && state.job.state !== "done");
  main.replaceChildren(
    el("h1", {}, "Protection"),
    el("p", { class: "quiet" }, state.demo ? "This is sample data, so the switches are off." : "You can switch while agents work. If a running machine cannot follow, the switch is amber and the machine is listed."),
    Object.values(state.mismatches || {}).some((one) => one.different.length || one.starting.length) ? el("p", { class: "quiet checking", role: "status" }, el("span", { class: "dot running" }), "Checking every 2 seconds") : "",
    failed ? jobCard() : "",
    on ? "" : el("div", { class: "note", role: "alert" }, icon("warning", "warning"), el("div", {}, "The saved switches cannot be read, so no session can start. Set a switch to repair this.")),
    el("section", {}, PROTECTIONS.map(({ name, title, text }) => {
      const active = Boolean(on && on[name]);
      const { different, starting, gated, unknown } = (state.mismatches || {})[name] || { different: [], starting: [], gated: [], unknown: state.demo || !on ? [] : ["The check"] };
      const partial = different.length + unknown.length > 0; // the switch and what runs do not match, or nobody knows
      return el("div", { class: "card" }, el("div", { class: "switch-row" },
        el("div", { class: "words" }, el("h3", {}, title), el("p", { class: "quiet" }, text)),
        el("span", { class: partial ? "pill warn" : "quiet" }, `${active ? "On" : "Off"}${different.length ? active ? ", not active everywhere" : ", still blocked" : partial ? ", not checked" : ""}`),
        toggle(name, title, active, partial)),
        unknown.length ? el("p", { class: "gap" }, icon("warning", "warning"), el("span", {}, `${unknown.join(" and ")} did not answer, so machines that already run could not be checked.`)) : null,
        different.map((vm) => el("div", { class: "gap" }, icon("warning", "warning"),
          el("span", {}, el("b", { class: "mono" }, vm.name), vm.folder ? [" (", el("span", { class: "mono" }, vm.folder), ")"] : "", name === "live_mount_guard" ? " runs without the live-mount guard" : active ? " was started with an open network. After one restart you can switch it while it runs" : " stays blocked until it stops", active ? ". Stopping it ends the agents in it." : ". It cannot be opened while it runs. Stop it, then start the agent again."),
          button("Stop it now", vm.action, vm.name, { danger: true, about: vm.name }))),
        gated.length ? el("div", { class: "gap quiet" }, icon("info"), el("span", {}, `${gated.join(", ")} ${active ? "no longer has" : "now has"} web access. The agent keeps running.`)) : null,
        starting.length ? el("p", { class: "gap quiet" }, el("span", { class: "dot running" }), `${starting.join(", ")} is starting. The agent starts after the protection is active.`) : null);
    })),
    el("section", {}, el("h2", {}, "What each position does"), el("div", { class: "card scroll" }, el("table", {},
      el("tr", {}, ["Feature", "Switch on", "Switch off", "What you give up"].map((h) => el("th", {}, h))),
      PROTECTIONS.map(({ title, on: yes, off, cost }) => el("tr", {}, [title, yes, off, cost].map((cell) => el("td", {}, cell))))))));
  if (had && focused) [...main.querySelectorAll("[data-focus]")].find((node) => node.getAttribute("data-focus") === focused)?.focus();
}

route();
refresh();
