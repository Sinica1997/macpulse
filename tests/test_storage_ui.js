// Unit-test the production settings renderer using a small DOM double. No browser or native I/O.
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const template = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag = tag; this.children = []; this.attrs = {}; this.events = {}; this.style = {}; this._text = ''; this.className = ''; this.root = false;
    this.classList = {add: name => { this.className += ' ' + name; }}; }
  get textContent() { return this._text + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  set textContent(text) { this._text = String(text); this.children = []; }
  get isConnected() { return this.root || !!(this.parent && this.parent.isConnected); }
  get visibleText() {
    if (this.hidden) return '';
    const children = this.tag === 'details' && !this.open ? this.children.filter(c => c.tag === 'summary') : this.children;
    return this._text + children.map(c => c instanceof Element ? c.visibleText : c).join('');
  }
  focus() { this.focused = true; }
  append(...children) { for (const child of children) { this.children.push(child); if (child instanceof Element) child.parent = this; } }
  replaceChildren(...children) { for (const c of this.children) if (c instanceof Element) c.parent = null; this.children = []; this._text = ''; this.append(...children); }
  setAttribute(name, value) { this.attrs[name] = value; if (name === 'value') this.value = String(value); }
  addEventListener(name, listener) { this.events[name] = listener; }
  querySelectorAll(selector) { const tags = selector.split(',').map(s => s.trim()); const result = []; const visit = node => { for (const c of node.children) if (c instanceof Element) { if (tags.includes(c.tag)) result.push(c); visit(c); } }; visit(this); return result; }
  querySelector(selector) { return this.querySelectorAll(selector)[0]; }
  async click() {
    if (this.disabled) return;
    if (this.tag === 'summary' && this.parent.tag === 'details') {
      this.parent.open = !this.parent.open;
      if (this.parent.events.toggle) this.parent.events.toggle();
    }
    if (this.events.click) await this.events.click();
  }
}
const settings = new Element('div'); settings.root = true;
const fixture = {ok: true, bytes: 8192, cache_bytes: 4096, scope: 'Estimated allocated storage', external: 'Managed by macOS', items: [
  {id: 'report', group: 'cache', label: '报告缓存', detail: '可以重新生成', action: '清理', can_clear: true, bytes: 4096, paths: ['/fixture/report.html'], existing_paths: ['/fixture/report.html']},
  {id: 'database', group: 'data', label: '扫描历史数据库', detail: '保留最新扫描', action: '清除较早历史', can_clear: false, records: 1, bytes: 4096, paths: ['/fixture/history.db'], existing_paths: ['/fixture/history.db']},
  {id: 'keychain', group: 'system', label: 'AI API Key', detail: '系统管理', keychain: true, tab: 'ai', paths: []},
  {id: 'source', group: 'program', label: '项目源码与资源', detail: '运行所需', paths: []},
  {id: 'temporary', group: 'cache', label: '临时文件', bytes: 0, present: false, paths: []},
  {id: 'legacy', group: 'data', label: '旧版软件记录', bytes: 65536, present: true, paths: ['/fixture/old-app']},
  {id: 'legacy-program', group: 'program', label: '旧版软件程序', bytes: 65536, present: true, paths: ['/fixture/old-program']}
]};
const calls = [];
const revealed = [];
const preferenceWrites = [];
let preferenceFailure = false;
let response = {ok: false, cancelled: true};
const context = {Node: Element, document: {createElement: tag => new Element(tag), getElementById: () => settings},
  window: {__mpUI: {'mp-page': 'settings'}}, IN_APP: true, state: {page: 'settings', setTab: 'storage'},
  store: {set() {}}, D: {config:{performance_history_days:2, performance_history_max_gb:1}, ai: {cache: {old: 'result'}}}, aiCache: new Map([['old', 'result']]),
  fmtB: number => number + ' B', shortPath: value => value, reveal: value => revealed.push(value), native() {},
  icon: () => new Element('svg'), infoTip: () => new Element('button'),
  cli: async (args, input) => { calls.push({args, input}); return args[1] === 'storage-get' ? fixture : response; },
  savePreferences: async items => {
    preferenceWrites.push(items);
    if (preferenceFailure) return {ok:false, error:'fixture preference failure'};
    const [key, value] = items[0].split('=');
    return {ok:true, config:{...context.D.config, [key]:Number(value)}};
  },
  renderSystemSettings() {}, renderRuleSettings() {}, renderAISettings() {}, renderPromptSettings() {}, renderScanSettings() {}};
vm.createContext(context);
const helpers = template.slice(template.indexOf('function h('), template.indexOf('const NS ='));
const renderer = template.slice(template.indexOf('function pfSection('), template.indexOf('function renderSystemSettings('));
vm.runInContext(helpers + renderer +
  template.slice(template.indexOf('let cfgSaveSeq ='), template.indexOf('window.mpPreferencesUpdated =')), context);
const flush = () => new Promise(resolve => setImmediate(resolve));
(async () => {
  context.renderSettings(); await flush();
  for (const label of ['存储与缓存', 'MacPulse 占用', '缓存与日志', '历史与设置', '应用文件', '性能日志']) assert(settings.visibleText.includes(label), label);
  const logSection = () => settings.querySelectorAll('div').find(e => e.className === 'pf-sec' && e.children[0]?.textContent.startsWith('性能日志'));
  const logDays = () => logSection().querySelectorAll('select')[0];
  const logLimit = () => logSection().querySelectorAll('input')[0];
  assert.deepStrictEqual(logDays().children.map(e => Number(e.attrs.value)), [1,2,3,4,5,6,7]);
  logDays().events.change({target:{value:'7'}}); await flush();
  assert.strictEqual(context.D.config.performance_history_days, 7);
  assert(logDays().children.find(e => Number(e.attrs.value) === 7).selected);
  logLimit().value = '0.25'; logLimit().events.change(); await flush();
  assert.strictEqual(context.D.config.performance_history_max_gb, 0.25);
  const written = preferenceWrites.length;
  logLimit().value = '0'; logLimit().events.change(); await flush();
  assert.strictEqual(preferenceWrites.length, written, 'invalid storage limits cannot be saved');
  assert(logSection().textContent.includes('0.01–100'));
  preferenceFailure = true;
  logDays().events.change({target:{value:'3'}}); await flush();
  assert.strictEqual(context.D.config.performance_history_days, 7);
  assert(logDays().children.find(e => Number(e.attrs.value) === 7).selected, 'failed saves restore the effective retention');
  assert(logSection().textContent.includes('fixture preference failure'));
  preferenceFailure = false;
  const system = new Element('div');
  vm.runInContext(template.slice(template.indexOf('function renderSystemSettings('), template.indexOf('function renderNotificationSettings(')), context);
  context.renderSystemSettings(system);
  assert(!system.textContent.includes('性能日志'), 'performance log controls live only under Storage & Cache');
  assert(!settings.textContent.includes('旧版软件'));
  assert(!settings.textContent.includes('AI API Key'));
  assert(!settings.visibleText.includes('清理…'));
  assert(!settings.querySelectorAll('details').some(e => e.className === 'storage-item' && e.children[0].textContent.startsWith('临时文件')));
  assert(!settings.visibleText.includes('/fixture'));
  const groups = settings.querySelectorAll('details').filter(e => e.className === 'storage-group');
  assert.strictEqual(groups.length, 3);
  assert(groups.every(e => !e.open));
  assert.strictEqual(settings.querySelectorAll('strong').find(e => e.className === 'storage-total').textContent, '8192 B');
  const chart = settings.querySelectorAll('div').find(e => e.className === 'storage-bar');
  assert.strictEqual(chart.children.length, 2);
  await chart.children[0].click();
  assert(groups[0].open);
  assert(groups[0].children[0].focused);
  const report = settings.querySelectorAll('details').find(e => e.className === 'storage-item' && e.textContent.includes('报告缓存'));
  await report.children[0].click();
  assert(settings.visibleText.includes('清理…'));
  assert(!report.visibleText.includes('/fixture/'), 'expanded items use compact location names instead of raw paths');
  assert.strictEqual(report.querySelectorAll('details').length, 0, 'locations do not add nested disclosures');
  const finder = report.querySelectorAll('button').find(b => b.textContent === '在 Finder 中显示');
  assert(finder);
  assert.strictEqual(finder.attrs.title, '/fixture/report.html');
  await finder.click();
  assert.deepStrictEqual(revealed, ['/fixture/report.html']);
  assert(!calls.some(c => c.args[1] === 'storage-clear'), 'revealing a location cannot start cleanup');
  assert(settings.querySelectorAll('button').some(b => b.textContent === '清除较早历史…' && b.disabled));
  assert(!settings.querySelectorAll('button').some(b => b.textContent === '删除程序'));
  const clean = () => settings.querySelectorAll('button').find(b => b.textContent === '清理…');
  await clean().click(); await flush();
  assert(settings.textContent.includes('已取消清理'));
  assert(settings.visibleText.includes('清理…'), 'open disclosures survive refresh after confirmation');
  assert.deepStrictEqual(Object.keys(calls.find(c => c.args[1] === 'storage-clear').input), ['id']);
  assert(calls.filter(c => c.args[1] === 'storage-get').length >= 2);
  response = {ok: false, error: '正在扫描'};
  await clean().click(); await flush();
  assert(settings.textContent.includes('清理未完成：正在扫描'));
  response = {ok: true, message: '缓存已清理'};
  await clean().click(); await flush();
  assert(settings.textContent.includes('缓存已清理'));
  await settings.querySelectorAll('button').find(b => b.textContent === '清空所有缓存…').click(); await flush();
  assert.strictEqual(calls.filter(c => c.args[1] === 'storage-clear').at(-1).input.id, 'all-cache');
  const retain = settings.querySelectorAll('input').find(e => e.attrs['aria-label'] === '清除历史时保留最近天数');
  retain.value = '2.5';
  const before = calls.length;
  await settings.querySelectorAll('button').find(b => b.textContent === '清除历史数据…').click(); await flush();
  assert.strictEqual(calls.length, before, 'invalid retention cannot call native cleanup');
  retain.value = '7';
  await settings.querySelectorAll('button').find(b => b.textContent === '清除历史数据…').click(); await flush();
  const batch = calls.filter(c => c.args[1] === 'storage-clear').at(-1).input;
  assert.strictEqual(batch.id, 'all-history'); assert.strictEqual(batch.keep_days, 7);
  context.window.mpStorageCleaned('{"id":"ai-cache"}');
  assert.strictEqual(context.aiCache.size, 0);
  assert.strictEqual(Object.keys(context.D.ai.cache).length, 0);
  context.window.mpStoragePreferencesReset();
  assert.strictEqual(Object.keys(context.window.__mpUI).length, 0);
  const oldBox = new Element('div'); oldBox.root = true;
  let deliver;
  context.cli = () => new Promise(resolve => { deliver = resolve; });
  const pending = context.renderStorageSettings(oldBox); oldBox.root = false;
  deliver(fixture); await pending;
  assert(oldBox.textContent.includes('正在统计'));
  assert(!oldBox.textContent.includes('MacPulse 占用'));
  context.IN_APP = false;
  context.renderSettings(); await flush();
  assert(settings.textContent.includes('在 MacPulse App 中管理'));
  assert(settings.textContent.includes('性能日志'));
  assert(settings.querySelectorAll('input, select').every(e => e.disabled), 'moved log settings remain read-only in browsers');
  assert(!settings.querySelectorAll('button').some(b => b.textContent === '清理…'));
  console.log('Storage settings rendering, cancellation, errors, refresh, native notifications and browser read-only checks passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
