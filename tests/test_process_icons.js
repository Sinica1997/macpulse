// Legacy anomaly snapshots must load icons without relying on a historical PID.
const assert = require('assert'), fs = require('fs'), path = require('path'), vm = require('vm');
const template = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag = tag; this.children = []; this.dataset = {}; this.attrs = {}; this.style = {}; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  setAttribute(key, value) {
    this.attrs[key] = value;
    if (key === 'data-app-icon') this.dataset.appIcon = value;
  }
  addEventListener() {}
}
const list = new Element('div'); list.isConnected = true;
function descendants(node) {
  return [node, ...node.children.filter(child => child instanceof Element).flatMap(descendants)];
}
const calls = [], context = {
  Node: Element, document: { createElement: tag => new Element(tag),
    querySelectorAll: () => descendants(list).filter(node => 'appIcon' in node.dataset) },
  window: {}, store: { get: (key, fallback) => fallback }, IN_APP: true, icon: () => new Element('svg'),
  native: (action, body) => calls.push({ action, body }), fmtB: String,
  performanceArchive: { range: 3600, eventUI: list, events: [] }, openPerformanceEvents: new Set(),
  performanceChartRows: () => [], performancePeakSample: row => row
};
vm.createContext(context);
vm.runInContext(template.slice(template.indexOf('function h('), template.indexOf('const NS =')) +
  template.slice(template.indexOf('const EVENT_GROUPS='), template.indexOf('function renderSystemEvents(')) +
  template.slice(template.indexOf('function drawSystemEvents('), template.indexOf('async function refreshPerformanceArchive(')) +
  template.slice(template.indexOf('/* ───────── 应用资源'), template.indexOf('function killProcessButton(')), context);
const plain = value => JSON.parse(JSON.stringify(value));
async function run() {
  const legacy = { pid: 5833, name: 'Codex (Renderer)', cpu: .3, mem: 1e9 };
  const current = { ...legacy, app_path: '/Applications/Codex.app', app_name: 'Codex' };
  context.performanceArchive.events = [{ id: 1, ts: Date.now() / 1000 - 10, title: '内存压力持续异常',
    message: '内存压力持续异常', kind: 'memory', value: 2, processes: [legacy, { ...legacy, pid: 42 }, current] }];
  context.drawSystemEvents();
  await Promise.resolve();
  assert.deepStrictEqual(plain(calls), [{ action: 'processIcons', body: {
    paths: ['/Applications/Codex.app'], names: ['Codex (Renderer)']
  } }], 'legacy names and current paths share a deduplicated request; PID never enters the icon lookup');
  context.drawSystemEvents(); await Promise.resolve();
  assert.strictEqual(calls.length, 1, 'redrawing while native icons are pending must not repeat requests');
  context.window.mpProcessIcons({ 'name:Codex (Renderer)': 'data:image/png;base64,legacy',
    '/Applications/Codex.app': 'data:image/png;base64,current' });
  let boxes = context.document.querySelectorAll('[data-app-icon]');
  assert.strictEqual(boxes.length, 3);
  assert.deepStrictEqual(boxes.map(box => box.children[0].attrs.src), [
    'data:image/png;base64,legacy', 'data:image/png;base64,legacy', 'data:image/png;base64,current'
  ], 'the native callback updates every visible row, including duplicate processes');
  context.drawSystemEvents();
  boxes = context.document.querySelectorAll('[data-app-icon]');
  assert.strictEqual(boxes[0].children[0].tag, 'img', 'cached icons survive event refreshes');
  context.processIdentity({ name: 'VTDecoderXPCService' }); await Promise.resolve();
  context.window.mpProcessIcons({ 'name:VTDecoderXPCService': '' });
  const service = context.processIdentity({ name: 'VTDecoderXPCService' }); await Promise.resolve();
  assert.strictEqual(service.children[0].children[0].tag, 'svg', 'unowned system processes keep the fallback');
  const before = calls.length;
  for (let i = 0; i < 130; i++) context.appIcon(undefined, 'Historical App ' + i);
  await Promise.resolve();
  assert.deepStrictEqual(calls.slice(before).map(call => call.body.names.length), [64, 64, 2],
    'large archives respect the native request limit');
  assert(calls.every(call => call.body.paths.length + call.body.names.length <= 64));
  console.log('Legacy anomaly icons, path priority, caching, callbacks, fallbacks and batching passed.');
}
run().catch(error => { console.error(error); process.exitCode = 1; });
