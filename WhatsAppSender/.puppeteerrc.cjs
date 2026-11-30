// Chrome for the WhatsApp sender is kept in this folder (.cache\puppeteer), not in the Windows user's profile:
// the Windows service runs as Local System, which has its own profile and would not find a Chrome installed
// under the logged-in user. install-service.bat downloads it here ("npx puppeteer browsers install chrome").
const { join } = require("path");

module.exports = {
  cacheDirectory: join(__dirname, ".cache", "puppeteer"),
};
