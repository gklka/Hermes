import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

function helper({active = true, owned = true, deliver = true} = {}) {
  const state = {'signin-7': {request: 'pending-request', owned}};
  const calls = {reads: 0, deliveries: [], closed: []};
  const browser = {
    runtime: {
      sendNativeMessage: async (_, message) => {
        if (message.operation === 'complete') { calls.deliveries.push(message); return {allowed: deliver}; }
        return {allowed: active && message.request === 'pending-request'};
      },
      onMessage: {addListener() {}},
    },
    storage: {local: {
      get: async key => ({[key]: state[key]}),
      set: async value => Object.assign(state, value),
      remove: async key => { delete state[key]; },
    }},
    cookies: {getAll: async () => {
      calls.reads++;
      return [
        {name: 'c_user', value: '123', domain: '.facebook.com', httpOnly: true},
        {name: 'xs', value: 'test-session', domain: '.facebook.com', httpOnly: true},
        {name: 'unrelated', value: 'excluded', domain: 'other.example'},
      ];
    }},
    tabs: {onRemoved: {addListener() {}}, remove: async id => calls.closed.push(id)},
    webNavigation: {onBeforeNavigate: {addListener() {}}},
  };
  const context = vm.createContext({browser, URL});
  vm.runInContext(fs.readFileSync(new URL('../../SafariSignInExtension/background.js', import.meta.url), 'utf8'), context);
  return {check: vm.runInContext('check', context), calls, state};
}

test('never reads cookies without a matching pending sign-in and bound tab', async () => {
  for (const active of [false, true]) {
    const h = helper({active});
    await h.check({id: 8, url: 'https://www.facebook.com/'});
    if (!active) await h.check({id: 7, url: 'https://www.facebook.com/'});
    assert.equal(h.calls.reads, 0);
  }
});

test('rejects other domains, lookalikes and incomplete sign-in routes', async () => {
  const h = helper();
  for (const url of ['https://facebook.com.evil.example/', 'https://other.example/', 'http://www.facebook.com/',
    'https://www.facebook.com/login/', 'https://www.facebook.com/login.php', 'https://www.facebook.com/checkpoint/',
    'https://www.facebook.com/two_step_verification/']) await h.check({id: 7, url});
  assert.equal(h.calls.reads, 0);
});

test('hands off Facebook HttpOnly session cookies and closes only the owned sign-in tab', async () => {
  for (const owned of [true, false]) {
    const h = helper({owned});
    await h.check({id: 7, url: 'https://www.facebook.com/'});
    assert.equal(h.calls.deliveries.length, 1);
    assert.equal(h.calls.deliveries[0].cookies.xs, 'test-session');
    assert.equal(h.calls.deliveries[0].cookies.unrelated, undefined);
    assert.deepEqual(h.calls.closed, owned ? [7] : []);
    assert.equal(h.state['signin-7'], undefined);
  }
});

test('does not close the browser tab when the app rejects delivery', async () => {
  const h = helper({deliver: false});
  await h.check({id: 7, url: 'https://www.facebook.com/'});
  assert.deepEqual(h.calls.closed, []);
  assert.ok(h.state['signin-7']);
});
