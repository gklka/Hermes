document.getElementById("allow").addEventListener("click", async () => {
  const granted = await browser.permissions.request({origins: ["https://*.facebook.com/*"]});
  document.getElementById("status").textContent = granted ? "Finish signing in to Facebook. Hermes will continue automatically." : "Facebook access is needed to finish signing in.";
  if (granted) await browser.runtime.sendMessage({operation: "continue"});
});
