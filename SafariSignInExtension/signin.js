// This isolated content script only wakes the sign-in helper; it reads no page data.
(() => {
  if (window.top !== window) return;
  let timer;
  const check = async () => {
    clearTimeout(timer);
    try {
      const state = await browser.runtime.sendMessage({operation: "check"});
      if (state?.watch) timer = setTimeout(check, 1000);
    } catch { /* The helper may be disabled or the sign-in cancelled. */ }
  };
  browser.runtime.onMessage.addListener(message => {
    if (message?.operation === "watch") check();
  });
  check();
})();
