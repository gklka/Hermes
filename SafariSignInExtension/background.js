"use strict";

const native = message => browser.runtime.sendNativeMessage("application.id", message);

// The networks Hermes signs in to (Shared/MessagingService.swift). Only the site of the sign-in
// under way is ever read.
const sites = {
  messenger: {
    domain: "facebook.com",
    verification: /\/(checkpoint|two_step_verification|recover|confirmemail|auth_platform)(\/|\.|$)/,
    login: /\/login(\/|\.|$)/,
    session: ["c_user", "xs"],
  },
  instagram: {
    domain: "instagram.com",
    // Not told by the page (no verification or login): Instagram changes pages without loading
    // them, and only sets sessionid once signing in (with its code) is done.
    session: ["ds_user_id", "sessionid", "csrftoken"],
  },
};
const inDomain = (host, domain) => host === domain || host.endsWith(`.${domain}`);
const siteURL = (value, site) => {
  try {
    const url = new URL(value);
    return site && url.protocol === "https:" && inDomain(url.hostname, site.domain) ? url : null;
  } catch { return null; }
};
const anySiteURL = value => Object.values(sites).map(site => siteURL(value, site)).find(Boolean) ?? null;
const bindingKey = tabId => `signin-${tabId}`;

async function bind(tabId, request, owned) {
  const reply = await native({operation: "authorize", request});
  if (reply?.allowed && Object.hasOwn(sites, reply.service)) {
    await browser.storage.local.set({[bindingKey(tabId)]: {request, owned}});
    await browser.tabs.sendMessage(tabId, {operation: "watch"}).catch(() => {});
  }
}

// Bind only the specific sign-in tab opened by Hermes, following its redirects.
browser.webNavigation.onBeforeNavigate.addListener(details => {
  if (details.frameId !== 0) return;
  const request = anySiteURL(details.url)?.searchParams.get("hermes_signin");
  if (request) bind(details.tabId, request, true).catch(() => {});
}, {url: Object.values(sites).flatMap(({domain}) => [{hostEquals: domain}, {hostSuffix: `.${domain}`}])});

// The site's cookies in the tab's own store: each Safari profile has a separate one.
async function siteCookies(tab, site) {
  const stores = await browser.cookies.getAllCookieStores().catch(() => []);
  const store = stores.find(store => store.tabIds?.includes(tab.id));
  const query = {url: `https://www.${site.domain}/`};
  if (store) query.storeId = store.id;
  const cookies = {};
  for (const cookie of await browser.cookies.getAll(query)) {
    if (inDomain(cookie.domain.replace(/^\./, ""), site.domain)) cookies[cookie.name] = cookie.value;
  }
  return cookies;
}

// Keeps watching the tab; tells Hermes why (only the reason's and missing cookies' names), once
// per reason.
async function wait(key, binding, reason, missing = []) {
  const told = [reason, ...missing].join(" ");
  if (binding.told !== told) {
    await browser.storage.local.set({[key]: {...binding, told}});
    await native({operation: "waiting", request: binding.request, reason, missing}).catch(() => {});
  }
  return true;
}

async function check(tab) {
  if (!anySiteURL(tab?.url) || tab.id == null) return false;
  const key = bindingKey(tab.id);
  const binding = (await browser.storage.local.get(key))[key];
  if (!binding) return false;
  const pending = await native({operation: "authorize", request: binding.request});
  if (!pending?.allowed || !Object.hasOwn(sites, pending.service)) { await browser.storage.local.remove(key); return false; }
  const site = sites[pending.service];
  const url = siteURL(tab.url, site);
  // On the other network's site for now (Instagram's "Log in with Facebook").
  if (!url) return wait(key, binding, "other-site");
  if (site.verification?.test(url.pathname)) return wait(key, binding, "verification");
  const cookies = await siteCookies(tab, site);
  const missing = site.session.filter(name => !cookies[name]);
  if (site.login?.test(url.pathname)) {
    if (missing.length) return wait(key, binding, "login-page", missing);
    // Already signed in, but Facebook can stay on the login page. Its home page tells whether
    // the session still works: if not, it leads back here. Tried once.
    if (!binding.triedHome) {
      await browser.storage.local.set({[key]: {...binding, triedHome: true}});
      await browser.tabs.update(tab.id, {url: `https://www.${site.domain}/`});
      return true;
    }
    return wait(key, binding, "login-page-with-session");
  }
  if (missing.length) return wait(key, binding, "no-session", missing);
  const delivered = await native({operation: "complete", request: binding.request, cookies});
  if (delivered?.allowed) {
    await browser.storage.local.remove(key);
    if (binding.owned) await browser.tabs.remove(tab.id);
    return false;
  }
  return wait(key, binding, "not-accepted");
}

// The popup's explicit grant also supports a sign-in tab opened before site access was granted.
browser.runtime.onMessage.addListener(async (message, sender) => {
  try {
    if (message?.operation === "check" && sender.tab) return {watch: await check(sender.tab)};
    if (message?.operation === "service" && !sender.tab) {
      const state = await native({operation: "status"});
      return {service: state?.allowed ? state.service : null};
    }
    if (message?.operation === "continue" && !sender.tab) {
      const state = await native({operation: "status"});
      const tabs = await browser.tabs.query({active: true, currentWindow: true});
      const tab = tabs.find(tab => siteURL(tab.url, sites[state?.service]));
      if (state?.allowed && tab) { await bind(tab.id, state.request, false); await check(tab); }
    }
  } catch { /* No credentials or response bodies are ever logged. */ }
  return {};
});

browser.tabs.onRemoved.addListener(tabId => browser.storage.local.remove(bindingKey(tabId)));
