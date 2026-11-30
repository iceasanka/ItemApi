// Local WhatsApp sender: logs into WhatsApp Web with your own number (scan the QR once; the login is kept in
// .wwebjs_auth) and sends what ItemApi / the till posts to it. No Business API.
// UNOFFICIAL - against WhatsApp's terms: use a spare shop number, and only message people who expect it (bills,
// order lists). Sends are queued one at a time with a random 1.5-4 s pause to look less like a bot.
//
//   GET  /status                                   -> { ready, state, me }
//   POST /send       { phone, message }            -> { ok, to }
//   POST /send-file  { phone, fileName, base64, mimetype?, caption? }   (e.g. a PDF bill)
//   both:            { group, ... } instead of phone = to a group, by its id (...@g.us from /groups)
//   GET  /groups                                   -> { ok, groups: [{ id, name, canSend, note }] }
//
// Only answers requests from this PC (127.0.0.1). Port: env PORT, default 3005.

const express = require("express");
const qrcode = require("qrcode-terminal");
const QRCode = require("qrcode");
const { Client, LocalAuth, MessageMedia } = require("whatsapp-web.js");

const PORT = Number(process.env.PORT) || 3005;

// Sri Lankan numbers: "077 123 4567" -> 94771234567; "+94..." / "0094..." / "94..." kept. Same as WhatsAppLink.tsx.
function toWhatsAppNumber(phone) {
  if (!phone) return null;
  let d = String(phone).replace(/\D/g, "");
  if (d.startsWith("00")) d = d.slice(2);
  if (d.length === 10 && d.startsWith("0")) d = "94" + d.slice(1);
  else if (d.length === 9 && !d.startsWith("0")) d = "94" + d;
  return d.length >= 10 && d.length <= 15 ? d : null;
}

let ready = false;
let state = "starting";
let lastQr = null;   // the QR to scan now (null = none waiting) - shown on http://localhost:3005/qr

// On a logout the library deletes the saved login while Chrome still has it open - on Windows that fails (EBUSY) and
// used to crash the sender. The login is just not deleted then; WhatsApp shows a new QR anyway.
class SafeLocalAuth extends LocalAuth {
  async logout() {
    try { await super.logout(); }
    catch (e) { console.warn("Could not clear the old login (", e.message, ") - scan the new QR."); }
  }
}

// a stray error inside the WhatsApp library must not stop the sender
process.on("unhandledRejection", (e) => console.error("Unhandled:", e?.message || e));
process.on("uncaughtException", (e) => console.error("Uncaught:", e?.message || e));

const client = new Client({
  authStrategy: new SafeLocalAuth({ dataPath: __dirname + "/.wwebjs_auth" }),
  authTimeoutMs: 120000,   // WhatsApp Web can take over 30 s (the default) to connect, mostly on the first start
  puppeteer: { headless: true, args: ["--no-sandbox", "--disable-setuid-sandbox"] },
});

client.on("qr", (qr) => {
  state = "waiting for QR scan";
  lastQr = qr;
  console.log("QR ready - open http://localhost:3005/qr in a browser on this PC, or scan the one below.");
  console.log("\nScan this with your phone: WhatsApp > Linked devices > Link a device\n");
  qrcode.generate(qr, { small: true });
});
client.on("authenticated", () => { state = "authenticated"; console.log("Logged in."); });
client.on("auth_failure", (m) => { ready = false; state = "auth failure: " + m; console.error("Login failed:", m); });
client.on("ready", () => { ready = true; state = "ready"; lastQr = null; console.log("WhatsApp ready as", client.info?.wid?.user); });
client.on("disconnected", (reason) => {
  ready = false; state = "disconnected: " + reason;
  if (reason === "LOGOUT") {
    // unlinked on the phone / login refused: the library reloads WhatsApp Web itself and a new QR follows
    console.error("Logged out - waiting for a new QR scan");
    return;
  }
  console.error("Disconnected:", reason, "- restarting in 10 s");
  setTimeout(async () => {
    try { await client.destroy(); } catch { /* already closed */ }
    start();
  }, 10000);
});

// a failed start (slow network, WhatsApp Web timeout) is tried again in 15 s
function start() {
  state = "starting";
  client.initialize().catch(async (e) => {
    state = "start failed: " + (e?.message || e) + " - retrying";
    console.error("Start failed:", e?.message || e, "- retrying in 15 s");
    try { await client.destroy(); } catch { /* already closed */ }
    setTimeout(start, 15000);
  });
}
start();

// one send at a time, with a random pause after each
let queue = Promise.resolve();
const pause = () => new Promise((r) => setTimeout(r, 1500 + Math.random() * 2500));
function enqueue(job) {
  const run = queue.then(job);
  queue = run.catch(() => {}).then(pause);
  return run;
}

async function chatIdFor(phone) {
  const num = toWhatsAppNumber(phone);
  if (!num) throw httpError(400, `"${phone}" is not a valid phone number`);
  const id = await client.getNumberId(num);
  if (!id) throw httpError(404, `${num} is not on WhatsApp`);
  return id._serialized;
}

// ---- groups (till balance reports). A group id only goes in "group", never in "phone": a customer's bill can't land
// in a group by a wrong phone number.
const GROUP_ID = /^[0-9]{5,30}(-[0-9]{5,20})?@g\.us$/;

const idText = (id) => (typeof id === "string" ? id : id?._serialized || id?.$1 || (id?.user ? id.user + "@" + (id.server || "") : ""));

// null = the shop's number can send to the group, else why not. Only says no when it is sure: WhatsApp may list the
// members by hidden ids (@lid), then our number can't be found among them.
function groupProblem(chat) {
  const members = chat.groupMetadata?.participants || [];
  const my = client.info?.wid?.user;
  const me = members.find((p) => idText(p.id).split("@")[0].split(":")[0] === my);
  if (!me) {
    const hidden = members.length === 0 || !my || members.some((p) => idText(p.id).endsWith("@lid"));
    return hidden ? null : "the shop's number is not in it";
  }
  if (chat.groupMetadata?.announce && !me.isAdmin && !me.isSuperAdmin) return "only admins can send";
  return null;
}

async function groupIdFor(group) {
  if (!GROUP_ID.test(String(group))) throw httpError(400, "not a WhatsApp group id");
  let chat = null;
  try { chat = await client.getChatById(String(group)); }
  catch (e) { console.error("group", group, "not read:", e.message); }
  if (!chat?.isGroup) throw httpError(404, "WhatsApp group not found - is the shop's number still in it?");
  const problem = groupProblem(chat);
  if (problem) throw httpError(403, `can't send to the group "${chat.name}": ${problem}`);
  return String(group);
}

function httpError(status, message) { const e = new Error(message); e.status = status; return e; }

const app = express();
app.use(express.json({ limit: "20mb" }));

// this PC only
app.use((req, res, next) => {
  const ip = req.socket.remoteAddress || "";
  if (ip === "127.0.0.1" || ip === "::1" || ip === "::ffff:127.0.0.1") return next();
  res.status(403).json({ ok: false, error: "local requests only" });
});

// the login QR as a page (refreshes itself - WhatsApp changes the QR every ~20 s)
app.get("/qr", async (req, res) => {
  const body = ready
    ? `<h2 style="color:#128C7E">Linked - WhatsApp is ready (${client.info?.wid?.user ?? ""})</h2>`
    : lastQr
      ? `<h2>Scan with the shop phone</h2><p>WhatsApp &gt; Linked devices &gt; Link a device</p><img src="${await QRCode.toDataURL(lastQr, { width: 320 })}">`
      : `<h2>Starting...</h2><p>${state}</p>`;
  res.send(`<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="${ready ? 30 : 5}">` +
    `<title>WhatsApp sender</title><body style="font-family:sans-serif;text-align:center;padding:24px">${body}</body>`);
});

app.get("/status",(req, res) => res.json({ ready, state, me: client.info?.wid?.user ?? null }));

function needReady(req, res, next) {
  if (ready) return next();
  res.status(503).json({ ok: false, error: "WhatsApp not ready (" + state + ")" });
}

app.post("/send", needReady, async (req, res) => {
  const { phone, group, message } = req.body || {};
  if (phone && group) return res.status(400).json({ ok: false, error: "phone or group, not both" });
  if (!message || !String(message).trim()) return res.status(400).json({ ok: false, error: "message is empty" });
  try {
    const to = await enqueue(async () => {
      const chatId = group ? await groupIdFor(group) : await chatIdFor(phone);
      const msg = await client.sendMessage(chatId, String(message));
      if (group && !msg) throw httpError(502, "WhatsApp did not confirm the message to the group");
      return chatId;
    });
    console.log(new Date().toISOString(), "sent text to", to);
    res.json({ ok: true, to });
  } catch (e) {
    console.error("send failed:", e.message);
    res.status(e.status || 500).json({ ok: false, error: e.message });
  }
});

app.get("/groups", needReady, async (req, res) => {
  try {
    const groups = (await client.getChats())
      .filter((c) => c.isGroup)
      .map((c) => {
        const note = groupProblem(c);
        return { id: idText(c.id), name: c.name || "", canSend: !note, note };
      })
      .filter((g) => GROUP_ID.test(g.id))
      .sort((a, b) => a.name.localeCompare(b.name));
    res.json({ ok: true, groups });
  } catch (e) {
    console.error("groups failed:", e.message);
    res.status(500).json({ ok: false, error: e.message });
  }
});

app.post("/send-file", needReady, async (req, res) => {
  const { phone, group, fileName, base64, mimetype, caption } = req.body || {};
  if (phone && group) return res.status(400).json({ ok: false, error: "phone or group, not both" });
  if (!base64 || !fileName) return res.status(400).json({ ok: false, error: "fileName and base64 are required" });
  try {
    const to = await enqueue(async () => {
      const chatId = group ? await groupIdFor(group) : await chatIdFor(phone);
      const media = new MessageMedia(mimetype || "application/pdf", base64, fileName);
      // a picture shows in the chat as a photo; anything else (PDF ...) as a file
      const isImage = String(media.mimetype).startsWith("image/");
      const msg = await client.sendMessage(chatId, media, { caption: caption || undefined, sendMediaAsDocument: !isImage });
      // the library gives nothing back (no error) when it could not send to the chat
      if (group && !msg) throw httpError(502, "WhatsApp did not confirm the message to the group");
      return chatId;
    });
    console.log(new Date().toISOString(), "sent file", fileName, "to", to);
    res.json({ ok: true, to });
  } catch (e) {
    console.error("send-file failed:", e.message);
    res.status(e.status || 500).json({ ok: false, error: e.message });
  }
});

app.listen(PORT, "127.0.0.1", () => console.log(`WhatsApp sender on http://localhost:${PORT}`));
