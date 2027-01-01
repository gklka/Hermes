// The site of the sign-in Hermes is waiting for; Facebook if there's none.
let site = {name: "Facebook", origin: "https://*.facebook.com/*"};
const element = id => document.getElementById(id);

browser.runtime.sendMessage({operation: "service"}).then(state => {
  if (state?.service !== "instagram") return;
  site = {name: "Instagram", origin: "https://*.instagram.com/*"};
  element("explanation").textContent = `Allow ${site.name} access to finish signing in to Hermes automatically.`;
  element("allow").textContent = `Allow ${site.name} Sign-In`;
}).catch(() => {});

element("allow").addEventListener("click", async () => {
  const granted = await browser.permissions.request({origins: [site.origin]});
  element("status").textContent = granted ? `Finish signing in to ${site.name}. Hermes will continue automatically.` : `${site.name} access is needed to finish signing in.`;
  if (granted) await browser.runtime.sendMessage({operation: "continue"});
});
