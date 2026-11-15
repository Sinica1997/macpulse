// Exercise the actual cleaner routes in one report scope with a small DOM.
const assert = require('assert'), fs = require('fs'), path = require('path'), vm = require('vm');
const source = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag = tag; this.children = []; this.attrs = {}; this.events = {}; this.dataset = {}; this.hidden = false; this._text = ''; this.style = {}; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; this._text = ''; }
  set textContent(value) { this._text = String(value); this.children = []; }
  get textContent() { return this._text + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  setAttribute(key, value) { this.attrs[key] = value; }
  addEventListener(key, handler) { this.events[key] = handler; }
  focus() {}
}
const pageIDs = ['overview', 'perf', 'growth', 'browse', 'cleanup', 'applications', 'large-files', 'settings'];
const pages = pageIDs.map(id => { const el = new Element('section'); el.dataset.page = id; return el; });
const tools = ['growth', 'browse'].map(id => { const el = new Element('div'); el.dataset.for = id; return el; });
const hosts = new Map(['nav', 'page-title', 'page-desc', 'filters', 'page-tools', 'cleanup-tabs', 'cleanup-hints', 'od-card'].map(id => [id, new Element('div')]));
function findID(el, id) { return el.attrs?.id === id ? el : el.children?.map(child => findID(child, id)).find(Boolean); }
const reads = [], preferences = [], hashes = [];
const stored = {};
const context = {Node: Element, URLSearchParams, document: {body: {dataset: {}}, createElement: tag => new Element(tag),
  getElementById: id => hosts.get(id) || [...hosts.values()].map(el => findID(el, id)).find(Boolean), querySelectorAll: selector => selector === '.page' ? pages : selector === '[data-for]' ? tools : []},
  state: {page: 'overview', ctab: 'hints', cleanupTab: 'hints'}, store: {get: (key, fallback) => stored[key] ?? fallback, set: (key, value) => { stored[key] = value; preferences.push([key, value]); }},
  window: {scrollTo() {}}, history: {replaceState: (...args) => hashes.push(args[2])}, location: {hash: ''},
  D: {limited: false}, hintsTotal: 0, selectedPeriod: () => null, fmtB: value => value + ' B',
  pathTotalBytes: () => 0, growthItems: () => [], icon: () => new Element('svg'), metaText: () => '概览说明',
  syncPerf() {}, renderPeriods: () => reads.push('periods')};
for (const name of ['renderBanner', 'renderHero', 'renderPerfSummary', 'renderTools', 'renderKpis', 'renderTrend', 'renderBreakdown', 'renderOverviewLists',
  'renderPerf', 'renderGrowth', 'renderTree', 'renderHints', 'renderApplicationCleanerPage', 'renderFiles', 'renderOpenDeleted', 'renderSettings']) {
  context[name] = () => reads.push(name);
}
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('), source.indexOf('const NS =')) +
  source.slice(source.indexOf('const PAGES ='), source.indexOf('function miniList(')) +
  source.slice(source.indexOf('const CLEANUP_PAGES ='), source.indexOf('/* ───────── 应用卸载')), context);

const expected = {cleanup: ['缓存清理', 'renderHints'], applications: ['应用卸载', 'renderApplicationCleanerPage'],
  'large-files': ['大文件', 'renderFiles']};
for (const [id, [title, ...renderers]] of Object.entries(expected)) {
  reads.length = 0;
  context.showPage(id);
  assert.strictEqual(context.state.page, id);
  assert.strictEqual(context.document.body.dataset.page, id);
  assert.strictEqual(hosts.get('page-title').textContent, title);
  assert.strictEqual(hosts.get('filters').hidden, true, 'cleanup features have independent controls rather than a global time range');
  assert.deepStrictEqual(reads, renderers, 'only the selected page renderers run');
  assert.deepStrictEqual(pages.filter(page => !page.hidden).map(page => page.dataset.page), [id]);
  assert.strictEqual(hashes.at(-1), '#/' + id);
  assert.strictEqual(hosts.get('page-tools').hidden, true);
  const nav = hosts.get('nav').children;
  assert.strictEqual(nav.filter(el => el.className === 'nav-group-label' && el.textContent === '存储清理').length, 1);
  assert.deepStrictEqual(nav.filter(el => el.attrs['aria-current'] === 'page').map(el => el.textContent.split('0 B')[0]), [title]);
}
for (const [tab, id] of Object.entries({hints:'cleanup', apps:'applications', orphans:'cleanup', files:'large-files', od:'cleanup'})) {
  context.openCleanup(tab);
  assert.strictEqual(context.state.page, id);
  assert.strictEqual(context.resolvePageRoute('#/cleanup?tab=' + tab), id);
  assert.strictEqual(context.resolvePageRoute('cleanup', tab), id);
}
context.showPage('applications');
const cacheNav = hosts.get('nav').children.find(el => el.textContent.startsWith('缓存清理'));
cacheNav.events.click();
assert.strictEqual(context.state.page, 'cleanup', 'cache navigation cannot reopen the previously used application tab');
assert.strictEqual(stored['mp-ctab'], 'od');
assert.strictEqual(stored['mp-cleanup-tab'], 'od', 'returning to cache cleanup preserves its selected tab');
assert.strictEqual(hosts.get('cleanup-hints').hidden, true);
assert.strictEqual(hosts.get('od-card').hidden, false);
reads.length = 0;
context.document.getElementById('cleanup-tab-hints').events.click();
assert.deepStrictEqual(reads, ['renderHints']);
assert.strictEqual(hosts.get('cleanup-hints').hidden, false);
assert.strictEqual(hosts.get('od-card').hidden, true);
assert.strictEqual(stored['mp-cleanup-tab'], 'hints');
assert.strictEqual(hashes.at(-1), '#/cleanup');
reads.length = 0;
context.document.getElementById('cleanup-tab-od').events.click();
assert.deepStrictEqual(reads, ['renderOpenDeleted']);
assert.strictEqual(hosts.get('cleanup-hints').hidden, true);
assert.strictEqual(hosts.get('od-card').hidden, false);
assert.strictEqual(hashes.at(-1), '#/cleanup?tab=od');
assert.strictEqual(context.resolvePageRoute('#/cleanup?tab=unknown', 'apps'), 'cleanup');
assert.strictEqual(context.resolvePageRoute('#/applications', 'od'), 'applications');
assert.strictEqual(context.resolvePageRoute('#/open-files', 'apps'), 'cleanup');
context.showPage('#/open-files');
assert.strictEqual(context.state.cleanupTab, 'od', 'old deleted-file links select the matching cache tab');
context.showPage('#/cleanup?tab=hints');
assert.strictEqual(context.state.cleanupTab, 'hints');
context.showPage('unknown');
assert.strictEqual(context.state.page, 'overview');
assert(source.includes('data-page="applications"') && source.includes('data-page="large-files"'));
assert(!source.includes('data-page="residues"') && !source.includes('apps-orphans') && !source.includes('残留清理'));
assert.strictEqual(context.resolvePageRoute('#/residues'), 'cleanup');
context.showPage('residues');
assert.strictEqual(context.state.page, 'cleanup', 'removed residue bookmarks return to cache cleanup');
assert(!source.includes('data-page="open-files"'), 'deleted open files now belong to the cache cleanup page');
assert(source.includes('id="cleanup-tabs"') && !source.includes('data-ctab='), 'only the two cache views share a tab container');
assert(source.includes('const hashPage = resolvePageRoute(location.hash, state.ctab);'), 'initial bookmarks use the same compatibility resolver');
console.log('Independent cleanup routes, cache tabs, sidebar navigation and legacy bookmark/preference migration passed.');
