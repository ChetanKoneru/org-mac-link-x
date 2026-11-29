// Run with: node --test test/selection-probe.test.cjs
// All browser, Accessibility, and foreground-app objects are fixtures.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const source = fs.readFileSync(path.join(__dirname, '../scripts/org-mac-link-selection.js'), 'utf8');
const url = 'https://fixture.test/page';
const title = 'Fixture page';
function browserPayload(value) { return { ...value, url, title }; }

function fixture(options = {}) {
  let identity = { bundle: options.bundle === undefined ? 'com.microsoft.edgemac' : options.bundle,
                   name: options.name || 'Microsoft Edge' };
  const events = [];
  const fragments = options.fragments || ['<b>Selected ✓</b>'];
  const page = {
    location: { href: url },
    document: {
      title,
      activeElement: options.active || { tagName: 'BODY' },
      createElement() {
        return { innerHTML: '', appendChild(fragment) { this.innerHTML += fragment.html; } };
      },
      createTextNode(text) { return { html: text }; },
    },
    window: {
      getSelection() {
        return {
          toString() { return options.text === undefined ? 'Selected ✓' : options.text; },
          rangeCount: fragments.length,
          getRangeAt(index) { return { cloneContents() { return { html: fragments[index] }; } }; },
        };
      },
    },
  };
  function wrapped(value) { return { value, isNil() { return value === null; } }; }
  function browserResult(code) {
    events.push('browser');
    if (options.changedDuringBrowser) identity = { bundle: 'other.app', name: 'Other' };
    if (options.browserError) throw new Error('Browser JavaScript disabled');
    return vm.runInNewContext(code, page);
  }
  const context = {
    console: { log() { events.push('diagnostic'); } },
    ObjC: { import() {}, unwrap(value) { return value.value; } },
    $: {
      NSUTF8StringEncoding: 4,
      NSString: { stringWithString(value) { return {
        dataUsingEncoding() { return {
          base64EncodedStringWithOptions() { return wrapped(Buffer.from(value, 'utf8').toString('base64')); },
        }; },
      }; } },
      NSWorkspace: { sharedWorkspace: {
      get frontmostApplication() {
        return {
          isNil() { return false; },
          bundleIdentifier: wrapped(identity.bundle),
          localizedName: wrapped(identity.name),
        };
      },
    } } },
    Application(name) {
      if (name === 'Emacs') return {
        running() { return !options.emacsNotRunning; },
        activate() {
          events.push('activate');
          if (options.activationError) throw new Error('Activation failed');
          identity = { bundle: 'org.gnu.Emacs', name: 'Emacs' };
        },
      };
      if (name !== 'System Events') {
        return { windows: [{ activeTab: {} }], documents: [{}],
                 execute(_tab, args) { return browserResult(args.javascript); },
                 doJavaScript(code) { return browserResult(code); } };
      }
      events.push('accessibility');
      const focused = { attributes: { byName(attribute) {
        assert.equal(attribute, 'AXSelectedText');
        return { value() {
          if (options.axError) throw new Error('Accessibility unavailable');
          return options.axText;
        } };
      } } };
      return { processes: { whose() { return [{ attributes: { byName(attribute) {
        assert.equal(attribute, 'AXFocusedUIElement');
        return { value() { return focused; } };
      } } }]; } } };
    },
  };
  vm.createContext(context);
  vm.runInContext(source, context);
  return {
    events,
    run(bundle = identity.bundle || '', name = identity.name) {
      return JSON.parse(context.run([bundle, name]));
    },
    snapshot(activate = true) {
      const fields = context.run(activate ? ['--snapshot', '--activate'] : ['--snapshot']).split('\n');
      assert.equal(fields.length, 3);
      return {
        bundle: fields[0],
        name: Buffer.from(fields[1], 'base64').toString('utf8'),
        selection: JSON.parse(Buffer.from(fields[2], 'base64').toString('utf8')),
      };
    },
  };
}

test('all supported browser adapters capture selected text and HTML', () => {
  for (const [bundle, name] of [
    ['com.microsoft.edgemac', 'Microsoft Edge'], ['com.apple.Safari', 'Safari'],
    ['com.google.Chrome', 'Google Chrome'], ['org.chromium.Chromium', 'Chromium'],
    ['com.brave.Browser', 'Brave Browser'],
  ]) {
    const f = fixture({ bundle, name });
    assert.deepEqual(f.run(), browserPayload({ status: 'selected', text: 'Selected ✓', html: '<b>Selected ✓</b>' }));
    assert.deepEqual(f.events, ['browser']);
  }
});

test('confirmed empty selection does not read Accessibility or clipboard', () => {
  const f = fixture({ text: ' \n ' });
  assert.deepEqual(f.run(), browserPayload({ status: 'none', text: '', html: null }));
  assert.deepEqual(f.events, ['browser']);
});

test('input selection uses its own value without stale page HTML', () => {
  const f = fixture({ active: { tagName: 'INPUT', type: 'text', value: 'A héllo B', selectionStart: 2, selectionEnd: 7 } });
  assert.deepEqual(f.run(), browserPayload({ status: 'selected', text: 'héllo', html: null }));
});

test('unselected textarea does not capture an old document range', () => {
  const f = fixture({ active: { tagName: 'TEXTAREA', value: 'Text', selectionStart: 1, selectionEnd: 1 } });
  assert.deepEqual(f.run(), browserPayload({ status: 'none', text: '', html: null }));
});

test('protected inputs are unavailable and never retried through Accessibility', () => {
  const f = fixture({ active: { tagName: 'INPUT', type: 'password' }, axText: 'must not read' });
  assert.throws(() => f.run(), /unavailable/);
  assert.deepEqual(f.events, ['browser']);
});

test('inaccessible frames and input selection APIs fall back to Accessibility', () => {
  for (const active of [{ tagName: 'IFRAME' }, { tagName: 'INPUT', type: 'email', selectionStart: null, selectionEnd: null }]) {
    const f = fixture({ active, axText: 'Frame selection' });
    assert.deepEqual(f.run(), { status: 'selected', text: 'Frame selection', html: null });
    assert.deepEqual(f.events, ['browser', 'accessibility']);
  }
});

test('selected HTML contains all ranges', () => {
  const f = fixture({ text: 'One\nTwo', fragments: ['<b>One</b>', '<i>Two</i>'] });
  assert.deepEqual(f.run(), browserPayload({ status: 'selected', text: 'One\nTwo', html: '<b>One</b>\n<i>Two</i>' }));
});

test('disabled browser JavaScript uses a supported Accessibility selection', () => {
  const f = fixture({ browserError: true, axText: 'AX selection' });
  assert.deepEqual(f.run(), { status: 'selected', text: 'AX selection', html: null });
});

test('non-browser Accessibility distinguishes empty strings from unsupported values', () => {
  assert.deepEqual(fixture({ bundle: 'example.app', axText: '' }).run(), { status: 'none', text: '', html: null });
  for (const axText of [undefined, null, 42]) {
    assert.throws(() => fixture({ bundle: 'example.app', axText }).run(), /unavailable/);
  }
  assert.throws(() => fixture({ bundle: 'example.app', axError: true }).run(), /unavailable/);
});

test('name-only apps are supported, and mismatched names are refused', () => {
  const f = fixture({ axText: 'Text' });
  assert.throws(() => f.run('com.microsoft.edgemac', 'Other'), /changed/);
  const named = fixture({ bundle: null, name: 'Together', axText: 'Text' });
  assert.deepEqual(named.run('', 'Together'), { status: 'selected', text: 'Text', html: null });
});

test('source changes during browser failure prevent reading another app', () => {
  const f = fixture({ browserError: true, changedDuringBrowser: true, axText: 'Other app text' });
  assert.throws(() => f.run(), /unavailable/);
  assert.deepEqual(f.events, ['browser']);
});

test('one snapshot captures identity and metadata before activating Emacs', () => {
  const f = fixture();
  assert.deepEqual(f.snapshot(), {
    bundle: 'com.microsoft.edgemac', name: 'Microsoft Edge',
    selection: browserPayload({ status: 'selected', text: 'Selected ✓', html: '<b>Selected ✓</b>' }),
  });
  assert.deepEqual(f.events, ['browser', 'activate']);
});

test('snapshot preserves native Unicode names and works without activation', () => {
  const f = fixture({ bundle: 'example.app', name: 'Tøgether "quoted"', axText: 'Selected ✓' });
  assert.equal(f.snapshot(false).name, 'Tøgether "quoted"');
  assert.deepEqual(f.events, ['accessibility']);
});

test('snapshot retains link fallback on unavailable selection', () => {
  const f = fixture({ browserError: true, axError: true });
  assert.deepEqual(f.snapshot().selection, { status: 'unavailable', text: '', html: null });
  assert.deepEqual(f.events, ['browser', 'accessibility', 'diagnostic', 'activate']);
});

test('snapshot does not start Emacs if it is not running, or mask activation failures', () => {
  const f = fixture({ emacsNotRunning: true });
  assert.equal(f.snapshot().bundle, 'com.microsoft.edgemac');
  assert.deepEqual(f.events, ['browser']);
  assert.throws(() => fixture({ activationError: true }).snapshot(), /Activation failed/);
});
