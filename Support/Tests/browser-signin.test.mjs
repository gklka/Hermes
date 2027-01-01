import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const sessions = {
  messenger: [
    {name: 'c_user', value: '123', domain: '.facebook.com', httpOnly: true},
    {name: 'xs', value: 'test-session', domain: '.facebook.com', httpOnly: true},
  ],
  instagram: [
    {name: 'ds_user_id', value: '456', domain: '.instagram.com'},
    {name: 'sessionid', value: 'test-session', domain: '.instagram.com', httpOnly: true},
    {name: 'csrftoken', value: 'token', domain: '.instagram.com'},
  ],
};

function helper({active = true, owned = true, deliver = true, service = 'messenger', session = sessions[service]} = {}) {
  const state = {'signin-7': {request: 'pending-request', owned}};
  const calls = {reads: 0, readURLs: [], readStores: [], deliveries: [], closed: [], waiting: [], opened: []};
  const browser = {
    runtime: {
      sendNativeMessage: async (_, message) => {
        if (message.operation === 'complete') { calls.deliveries.push(message); return {allowed: deliver}; }
        if (message.operation === 'waiting') calls.waiting.push(message);
        return {allowed: active && message.request === 'pending-request', service};
      },
      onMessage: {addListener() {}},
    },
    storage: {local: {
      get: async key => ({[key]: state[key]}),
      set: async value => Object.assign(state, value),
      remove: async key => { delete state[key]; },
    }},
    // The sign-in tab is in a Safari profile of its own; the default one isn't signed in.
    cookies: {
      getAllCookieStores: async () => [{id: 'default', tabIds: [1]}, {id: 'profile', tabIds: [7]}],
      getAll: async ({url, storeId}) => {
        calls.reads++;
        calls.readURLs.push(url);
        calls.readStores.push(storeId);
        return storeId === 'profile' ? [...session, {name: 'unrelated', value: 'excluded', domain: 'other.example'}] : [];
      },
    },
    tabs: {
      onRemoved: {addListener() {}},
      remove: async id => calls.closed.push(id),
      update: async (id, {url}) => calls.opened.push([id, url]),
    },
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
    'https://www.facebook.com/checkpoint/', 'https://www.facebook.com/two_step_verification/']) await h.check({id: 7, url});
  assert.equal(h.calls.reads, 0);
});

test('leaves Facebook\'s login page for its home page once, if already signed in', async () => {
  const h = helper();
  for (let i = 0; i < 2; i++) assert.equal(await h.check({id: 7, url: 'https://www.facebook.com/login/'}), true);
  assert.deepEqual(h.calls.opened, [[7, 'https://www.facebook.com/']]);
  assert.equal(h.calls.deliveries.length, 0);
});

test('reads the cookies of the tab\'s own Safari profile', async () => {
  for (const [service, url] of [['messenger', 'https://www.facebook.com/'], ['instagram', 'https://www.instagram.com/']]) {
    const h = helper({service});
    await h.check({id: 7, url});
    assert.deepEqual(h.calls.readStores, ['profile']);
    assert.equal(h.calls.deliveries.length, 1);
  }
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

test('hands off an Instagram session once signing in is finished', async () => {
  const h = helper({service: 'instagram'});
  await h.check({id: 7, url: 'https://instagram.com.evil.example/'});
  assert.equal(h.calls.reads, 0);
  // The address can still be the login page's after signing in.
  await h.check({id: 7, url: 'https://www.instagram.com/accounts/login/'});
  assert.deepEqual(h.calls.readURLs, ['https://www.instagram.com/']);
  const {cookies} = h.calls.deliveries[0];
  assert.equal(cookies.sessionid, 'test-session');
  assert.equal(cookies.unrelated, undefined);
  assert.deepEqual(h.calls.closed, [7]);
});

test('reads only the site being signed in to', async () => {
  // "Log in with Facebook" on Instagram passes through Facebook: wait, without reading it.
  const instagram = helper({service: 'instagram'});
  assert.equal(await instagram.check({id: 7, url: 'https://www.facebook.com/'}), true);
  assert.equal(instagram.calls.reads, 0);
  assert.ok(instagram.state['signin-7']);
  const messenger = helper();
  await messenger.check({id: 7, url: 'https://www.instagram.com/'});
  assert.equal(messenger.calls.reads, 0);
});

test('waits for the whole session', async () => {
  const h = helper({service: 'instagram', session: sessions.instagram.slice(0, 2)});
  assert.equal(await h.check({id: 7, url: 'https://www.instagram.com/'}), true);
  await h.check({id: 7, url: 'https://www.instagram.com/'});
  assert.equal(h.calls.deliveries.length, 0);
  // Says which cookie is missing, once and without any values.
  assert.equal(JSON.stringify(h.calls.waiting),
    JSON.stringify([{operation: 'waiting', request: 'pending-request', reason: 'no-session', missing: ['csrftoken']}]));
});

test('does not close the browser tab when the app rejects delivery', async () => {
  const h = helper({deliver: false});
  await h.check({id: 7, url: 'https://www.facebook.com/'});
  assert.deepEqual(h.calls.closed, []);
  assert.ok(h.state['signin-7']);
});
