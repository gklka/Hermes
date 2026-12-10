"use strict";

const native = message => browser.runtime.sendNativeMessage("application.id", message);
const facebookURL = value => {
  try {
    const url = new URL(value);
    return url.protocol === "https:" && (url.hostname === "facebook.com" || url.hostname.endsWith(".facebook.com")) ? url : null;
  } catch { return null; }
};
const bindingKey = tabId => `signin-${tabId}`;

async function bind(tabId, request, owned) {
  const reply = await native({operation: "authorize", request});
  if (reply?.allowed) {
    await browser.storage.local.set({[bindingKey(tabId)]: {request, owned}});
    await browser.tabs.sendMessage(tabId, {operation: "watch"}).catch(() => {});
  }
}

// Bind only the specific sign-in tab opened by Hermes, following its redirects.
browser.webNavigation.onBeforeNavigate.addListener(details => {
  if (details.frameId !== 0) return;
  const request = facebookURL(details.url)?.searchParams.get("hermes_signin");
  if (request) bind(details.tabId, request, true).catch(() => {});
}, {url: [{hostEquals: "facebook.com"}, {hostSuffix: ".facebook.com"}]});

async function check(tab) {
  const url = facebookURL(tab?.url);
  if (!url || tab.id == null) return false;
  const key = bindingKey(tab.id);
  const binding = (await browser.storage.local.get(key))[key];
  if (!binding) return false;
  const pending = await native({operation: "authorize", request: binding.request});
  if (!pending?.allowed) { await browser.storage.local.remove(key); return false; }
  if (/\/(login|checkpoint|two_step_verification|recover|confirmemail|auth_platform)(\/|\.|$)/.test(url.pathname)) return true;
  const values = await browser.cookies.getAll({url: "https://www.facebook.com/"});
  const cookies = {};
  for (const cookie of values) {
    const domain = cookie.domain.replace(/^\./, "");
    if (domain === "facebook.com" || domain.endsWith(".facebook.com")) cookies[cookie.name] = cookie.value;
  }
  if (!cookies.c_user || !cookies.xs) return true;
  const delivered = await native({operation: "complete", request: binding.request, cookies});
  if (delivered?.allowed) {
    await browser.storage.local.remove(key);
    if (binding.owned) await browser.tabs.remove(tab.id);
    return false;
  }
  return true;
}

// The popup's explicit grant also supports a sign-in tab opened before site access was granted.
browser.runtime.onMessage.addListener(async (message, sender) => {
  try {
    if (message?.operation === "check" && sender.tab) return {watch: await check(sender.tab)};
    if (message?.operation === "continue" && !sender.tab) {
      const state = await native({operation: "status"});
      const tabs = await browser.tabs.query({active: true, currentWindow: true});
      const tab = tabs.find(tab => facebookURL(tab.url));
      if (state?.allowed && tab) { await bind(tab.id, state.request, false); await check(tab); }
    }
  } catch { /* No credentials or response bodies are ever logged. */ }
  return {};
});

browser.tabs.onRemoved.addListener(tabId => browser.storage.local.remove(bindingKey(tabId)));
