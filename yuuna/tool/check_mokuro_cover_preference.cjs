const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { runInNewContext } = require('node:vm');

const reader = readFileSync(join(__dirname,
  '../lib/src/pages/implementations/mokuro_catalog_browse_page.dart'), 'utf8');
const install = reader.match(/static const _installMokuroLayoutJs = r'''([\s\S]*?)''';/)[1];

function menuItem(checked) {
  const listeners = new Map();
  return {
    checked,
    addEventListener(type, handler) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(handler);
    },
    fire(type) {
      for (const handler of listeners.get(type) ?? []) handler();
    },
  };
}

const device = { cover: null, writes: 0 };
function openVolume(nativeCover, position = 0) {
  const cover = menuItem(nativeCover);
  const reset = menuItem();
  const menuEvents = { menuHasCover: cover, menuReset: reset };
  const web = {
    state: { hasCover: nativeCover, singlePageView: false, page_idx: 0, page2_idx: -1 },
    document: { getElementById: id => menuEvents[id] },
    menuDoublePageView: {},
    pc: { style: {} },
    jidoujishoSpread: { single: false, gutter: 0 },
    addEventListener() {},
    flutter_inappwebview: {
      callHandler(name, checked) {
        assert.equal(name, 'saveMokuroCoverPreference');
        assert.equal(typeof checked, 'boolean');
        device.cover = checked;
        device.writes++;
      },
    },
    // The legacy Mokuro reader pairs adjacent pages, offset by the cover.
    updatePage(index) {
      const state = web.state;
      const startsPair = page => state.singlePageView ||
        (state.hasCover ? page === 0 || page % 2 === 1 : page % 2 === 0);
      state.page_idx = startsPair(index) ? index : index - 1;
      state.page2_idx = startsPair(state.page_idx + 1) ? -1 : state.page_idx + 1;
    },
  };
  web.window = web;
  cover.addEventListener('click', () => {
    web.state.hasCover = cover.checked;
    web.updatePage(web.state.page_idx);
  });
  reset.addEventListener('click', () => {
    const page = web.state.page_idx;
    web.state = { hasCover: false, singlePageView: false, page_idx: 0, page2_idx: -1 };
    cover.checked = false;
    web.updatePage(page);
  });

  runInNewContext(`(${install})(${position}, ${device.cover});
    jidoujishoApplySpread();`, web);

  return {
    web,
    cover,
    reset,
    selectCover(checked) {
      cover.checked = checked;
      cover.fire('click');
      cover.fire('change');
    },
    pages: () => [web.state.page_idx, web.state.page2_idx],
    bookmark: () => [web.jidoujishoProgress.page_idx, web.jidoujishoProgress.page2_idx],
  };
}

const unset = openVolume(true);
assert.equal(unset.cover.checked, true);
assert.deepEqual(unset.pages(), [0, -1]);
assert.equal(device.writes, 0, 'opening a volume must not save its native setting');

unset.selectCover(false);
assert.equal(device.cover, false);
assert.deepEqual(unset.pages(), [0, 1]);
const disabled = openVolume(true);
assert.equal(disabled.cover.checked, false);
assert.equal(disabled.web.state.hasCover, false);
assert.deepEqual(disabled.pages(), [0, 1], 'explicit false applies to the first spread');

disabled.selectCover(true);
const enabled = openVolume(false, 4);
assert.equal(enabled.cover.checked, true);
assert.deepEqual(enabled.pages(), [3, 4], 'restored cover and resume page affect the first spread');
assert.deepEqual(enabled.bookmark(), [4, -1]);
assert.equal(device.writes, 2, 'restoring the preference must not write it again');

let layoutOnly;
enabled.web.jidoujishoAfterUpdatePage = (_oldPage, _oldSecondPage, layout) => {
  layoutOnly = layout;
};
enabled.selectCover(false);
assert.deepEqual(enabled.pages(), [4, 5]);
assert.deepEqual(enabled.bookmark(), [4, -1]);
assert.equal(layoutOnly, true, 'changing cover must not trigger Drive page revision');
enabled.web.jidoujishoSpread.single = true;
enabled.web.jidoujishoApplySpread();
assert.deepEqual(enabled.pages(), [4, -1]);
assert.deepEqual(enabled.bookmark(), [4, -1]);
enabled.web.updatePage(5);
assert.deepEqual(enabled.bookmark(), [5, -1]);
assert.equal(layoutOnly, false, 'ordinary page turns must still save progress');

enabled.selectCover(true);
enabled.reset.fire('click');
assert.equal(device.cover, false, 'menu reset saves the native default');
assert.deepEqual(enabled.bookmark(), [5, -1]);
console.log('Mokuro cover preference checks passed.');
