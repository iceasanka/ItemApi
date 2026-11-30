// Installs / uninstalls the WhatsApp sender (server.js) as a Windows service, through node-windows (winsw).
// Run from the .bat files as Administrator:
//   node service.js install     -> install-service.bat
//   node service.js uninstall   -> uninstall-service.bat
// Service name in services.msc: "WhatsApp Sender" (sc / net name: whatsappsender.exe). Runs as Local System,
// starts with Windows, restarts itself if node stops. Logs: WhatsAppSender\logs.
const fs = require("fs");
const path = require("path");
const { Service } = require("node-windows");

const action = (process.argv[2] || "").toLowerCase();
if (action !== "install" && action !== "uninstall") {
  console.error("Usage: node service.js install|uninstall");
  process.exit(1);
}

const svc = new Service({
  name: "WhatsApp Sender",
  description: "Sends ItemApi order lists and bills from the shop's WhatsApp (WhatsApp Web). Login QR: http://localhost:3005/qr",
  script: path.join(__dirname, "server.js"),
  workingDirectory: __dirname,
  logpath: path.join(__dirname, "logs"),
  // Chrome is in this folder (see .puppeteerrc.cjs) - Local System has no access to the user's own copy
  env: [{ name: "PUPPETEER_CACHE_DIR", value: path.join(__dirname, ".cache", "puppeteer") }],
  wait: 5,          // seconds before a restart after node stops
  grow: 0.5,
  maxRestarts: 10,
  stopparentfirst: true,
});

svc.on("install", () => { console.log("Installed. Starting..."); svc.start(); });
svc.on("alreadyinstalled", () => console.log("Already installed. To reinstall: uninstall-service.bat, then install-service.bat."));
svc.on("start", () => console.log("Started. Scan the QR (first time only): http://localhost:3005/qr"));
svc.on("uninstall", () => console.log("Uninstalled."));
svc.on("alreadyuninstalled", () => console.log("Not installed."));
svc.on("invalidinstallation", () => console.log("The service files in .\\daemon are incomplete - run uninstall-service.bat, then install-service.bat."));
svc.on("error", (e) => { console.error("Error:", e?.message || e); process.exitCode = 1; });

if (action === "install") {
  // winsw writes its log before it makes this folder: without it the service starts and stops at once
  fs.mkdirSync(path.join(__dirname, "logs"), { recursive: true });
  svc.install();
} else svc.uninstall();
