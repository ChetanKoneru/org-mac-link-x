// Read-only selection probe.  It returns a JSON value on every expected path.
ObjC.import('AppKit');
function selectionInPage() {
  var active = document.activeElement;
  var text = '';
  function payload(status, value, html) { return JSON.stringify({status: status, text: value, html: html, url: location.href, title: document.title}); }
  if (active && /^(INPUT|TEXTAREA)$/.test(active.tagName)) {
    if (active.type === 'password') return payload('unavailable', '', null);
    if (typeof active.selectionStart !== 'number' || typeof active.selectionEnd !== 'number')
      return payload('inaccessible', '', null);
    text = active.value.substring(active.selectionStart, active.selectionEnd);
    return payload(text.trim() ? 'selected' : 'none', text.trim() ? text : '', null);
  }
  if (active && active.tagName === 'IFRAME') return payload('inaccessible', '', null);
  var selection = window.getSelection();
  text = selection ? selection.toString() : '';
  if (!text.trim()) return payload('none', '', null);
  var container = document.createElement('div');
  for (var index = 0; index < selection.rangeCount; index++) {
    if (index) container.appendChild(document.createTextNode('\n'));
    container.appendChild(selection.getRangeAt(index).cloneContents());
  }
  return payload('selected', text, container.innerHTML);
}
var browserCode = '(' + selectionInPage.toString() + ')()';

function unavailable() { return {status: 'unavailable', text: '', html: null}; }
var expectedBundle = '';
var expectedName = '';
function sourceMatches() {
  var current = $.NSWorkspace.sharedWorkspace.frontmostApplication;
  if (current.isNil()) return false;
  if (expectedBundle && (current.bundleIdentifier.isNil() || ObjC.unwrap(current.bundleIdentifier) !== expectedBundle)) return false;
  if (expectedName && (current.localizedName.isNil() || ObjC.unwrap(current.localizedName) !== expectedName)) return false;
  return true;
}
function axSelection() {
  try {
    if (!sourceMatches()) return unavailable();
    var se = Application('System Events');
    var p = se.processes.whose({frontmost: true})[0];
    var focused = p.attributes.byName('AXFocusedUIElement').value();
    var value = focused.attributes.byName('AXSelectedText').value();
    if (typeof value !== 'string') return unavailable();
    return value.trim() ? {status: 'selected', text: value, html: null} : {status: 'none', text: '', html: null};
  } catch (_) { return unavailable(); }
}
function browserSelection(appName, chromium) {
  try {
    var app = Application(appName);
    var result = chromium
      ? app.execute(app.windows[0].activeTab, {javascript: browserCode})
      : app.doJavaScript(browserCode, {in: app.documents[0]});
    var parsed = JSON.parse(result);
    return parsed.status === 'inaccessible' ? axSelection() : parsed;
  } catch (_) { return axSelection(); }
}
function run(argv) {
  if (argv[0] === '--snapshot') {
    var app = $.NSWorkspace.sharedWorkspace.frontmostApplication;
    if (app.isNil()) throw new Error('No frontmost application');
    var id = app.bundleIdentifier.isNil() ? '' : ObjC.unwrap(app.bundleIdentifier);
    var name = app.localizedName.isNil() ? '' : ObjC.unwrap(app.localizedName);
    if (!id && !name) throw new Error('No frontmost application metadata');
    var selection;
    try { selection = run([id, name]); }
    catch (_) {
      console.log('org-mac-link capture: Source selection is unavailable; capturing a link instead');
      selection = JSON.stringify(unavailable());
    }
    if (argv[1] === '--activate') { var emacs = Application('Emacs'); if (emacs.running()) emacs.activate(); }
    function encode(value) { return ObjC.unwrap($.NSString.stringWithString(value).dataUsingEncoding($.NSUTF8StringEncoding).base64EncodedStringWithOptions(0)); }
    return id + '\n' + encode(name) + '\n' + encode(selection);
  }
  var bundle = argv[0] || '';
  expectedBundle = bundle;
  expectedName = argv[1] || '';
  if ((!expectedBundle && !expectedName) || !sourceMatches())
    throw new Error('Frontmost application changed before selection probe');
  var result;
  switch (bundle) {
  case 'com.apple.Safari': result = browserSelection('Safari', false); break;
  case 'com.microsoft.edgemac': result = browserSelection('Microsoft Edge', true); break;
  case 'com.google.Chrome': result = browserSelection('Google Chrome', true); break;
  case 'org.chromium.Chromium': result = browserSelection('Chromium', true); break;
  case 'com.brave.Browser': result = browserSelection('Brave Browser', true); break;
  default: result = axSelection();
  }
  if (result.status === 'unavailable') throw new Error('Source selection is unavailable');
  return JSON.stringify(result);
}
