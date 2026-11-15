// Exercise the production settings renderer and persistence callbacks without native I/O.
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');
const path = require('path');
const source = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag = tag; this.children = []; this.events = {}; this.attrs = {}; this.classList = {add() {}, remove() {}}; }
  set textContent(value) { this.text = value; this.children = []; }
  get textContent() { return (this.text || '') + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  setAttribute(k, v) { this.attrs[k] = v; }
  addEventListener(k, fn) { this.events[k] = fn; }
  querySelectorAll(selector) {
    return this.children.flatMap(c => c instanceof Element ?
      [...(selector.split(', ').includes(c.tag) ? [c] : []), ...c.querySelectorAll(selector)] : []);
  }
  querySelector() { return this.querySelectorAll('input').find(e => e.attrs['aria-label'] === '文件变化增量更新'); }
}
const box = new Element('div');
const config = {interval_hours: 6, scan_interval_hours: 6, incremental_scan: false, incremental_interval_seconds: 3600};
const calls = [];
let fail = false;
const context = {Node: Element, document: {createElement: tag => new Element(tag)}, IN_APP: true,
  D: {config, latest: {full_ts: 1000}}, latestTs: 1000, fmtTime: String, infoTip: () => new Element('button'),
  native() {}, savePreferences: async items => {
    calls.push(items);
    if (fail) return {ok: false, error: 'fixture failure'};
    const [key, value] = items[0].split('=');
    return {ok: true, config: {...config, [key]: key === 'incremental_scan' ? value === 'on' : Number(value)}};
  }};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('), source.indexOf('const NS =')) +
  source.slice(source.indexOf('function pfSection('), source.indexOf('function renderSettings(')) +
  source.slice(source.indexOf('function renderScanSettings('), source.indexOf('window.mpPreferencesUpdated =')), context);
const flush = () => new Promise(resolve => setImmediate(resolve));
const rows = () => box.querySelectorAll('div').filter(e => e.className === 'pf-row');
const intervalRow = () => rows().find(e => e.textContent.startsWith('文件变化更新间隔'));
const toggle = () => box.querySelector();
(async () => {
  context.renderScanSettings(box);
  assert(intervalRow().hidden, 'interval is hidden while incremental updates are off');
  toggle().checked = true; toggle().events.change(); await flush();
  assert.strictEqual(intervalRow().hidden, false);
  const select = intervalRow().querySelectorAll('select')[0];
  assert.deepStrictEqual(select.children.map(o => Number(o.attrs.value)),
    [3600, 10800, 21600, 43200, 86400, 172800, 259200, 604800, 2592000]);
  await select.events.change({target: {value: '10800'}});
  assert.strictEqual(config.incremental_interval_seconds, 10800);
  assert(!box.textContent.includes('已存储'), 'successful setting changes do not show a saved message');
  context.renderScanSettings(box);
  assert(intervalRow().querySelectorAll('select')[0].children.find(o => Number(o.attrs.value) === 10800).selected);
  fail = true;
  toggle().checked = false; toggle().events.change(); await flush();
  assert.strictEqual(intervalRow().hidden, false, 'failed saves keep the effective setting');
  assert.strictEqual(toggle().checked, true);
  assert(box.textContent.includes('存储失败：fixture failure'), 'failed saves remain visible');
  fail = false;
  toggle().checked = false; toggle().events.change(); await flush();
  assert.strictEqual(intervalRow().hidden, true);
  assert.strictEqual(config.incremental_interval_seconds, 10800, 'switching off preserves the chosen interval');
  assert(calls.every(items => items.length === 1), 'each interaction saves only its own setting');
  context.IN_APP = false; context.renderScanSettings(box);
  assert(box.querySelectorAll('select, input').every(e => e.disabled), 'browser view remains read-only');
  console.log('Scan settings visibility, all interval choices, persistence and failed-save recovery passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
