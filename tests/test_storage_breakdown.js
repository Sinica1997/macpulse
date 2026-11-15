// Exercise real chart rendering and tooltip behavior with isolated accounting fixtures.
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const template = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) {
    this.tag = tag; this.children = []; this.attrs = {}; this.events = {}; this.style = {}; this._text = '';
    this.classList = {toggle: (name, on) => { this[name] = on; }};
    this.offsetWidth = 320; this.offsetHeight = 180;
  }
  get textContent() { return this._text + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  set textContent(value) { this._text = String(value); this.children = []; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = []; this._text = ''; this.append(...children); }
  setAttribute(key, value) { this.attrs[key] = value; }
  addEventListener(key, listener) { this.events[key] = listener; }
  getBoundingClientRect() { return {left: 150, width: 100, bottom: 300}; }
}
const helpers = template.slice(template.indexOf('function h('), template.indexOf('const NS ='));
const tooltip = template.slice(template.indexOf('const gtip ='), template.indexOf('/* 说明气泡'));
const labels = template.slice(template.indexOf('const ROOT_LABELS ='), template.indexOf('const used ='));
const renderer = template.slice(template.indexOf('function renderBreakdown('), template.indexOf('function pathCell('));
function fixture({volumes = true, small = 5, unknown = 200, roots = ['/Users', '/Applications', '/opt']} = {}) {
  const elements = Object.fromEntries(['gtip', 'bd-head', 'segbar', 'legend', 'bd-table'].map(id => [id, new Element('div')]));
  const globalEvents = {};
  let headerOptions;
  const context = {Node: Element, document: {createElement: tag => new Element(tag), getElementById: id => elements[id]},
    D: {home: '/Users/fixture', roots, latest: {total: 1000, free: 195, denied: ['/blocked']}},
    KB: 1, nodes: new Map([['/Users', {kb: 400}], ['/Applications', {kb: 100}], ['/opt', {kb: small}]]),
    sysBytes: volumes ? 100 : null, unscannedBytes: unknown, sysDetail: '系统 80 B、虚拟内存 20 B',
    fmtB: b => `${b} B`, shortPath: p => p, innerWidth: 800, innerHeight: 600,
    requestAnimationFrame() {}, addEventListener: (type, fn) => { globalEvents[type] = fn; },
    fill: (el, ...children) => el.replaceChildren(...children),
    cardHead: (title, options) => { headerOptions = options; const e = new Element('h2'); e.textContent = title; return e; }};
  vm.createContext(context);
  vm.runInContext(helpers + tooltip + labels + renderer, context);
  context.renderBreakdown();
  const segments = elements.segbar.children;
  const segment = name => segments.find(e => e.attrs['aria-label'].startsWith(name + ' '));
  return {context, elements, segments, segment, globalEvents, headerOptions};
}
let result = fixture();
assert(!result.headerOptions.tip, 'category explanations live on the bar');
const users = result.segment('用户'), apps = result.segment('应用程序');
users.events.pointermove({clientX: 780, clientY: 590});
assert(result.elements.gtip.textContent.includes('个人文件、下载、照片'));
assert(result.elements.gtip['has-description']);
assert(parseInt(result.elements.gtip.style.left) + 320 <= 792);
assert(parseInt(result.elements.gtip.style.top) + 180 <= 592);
apps.events.pointerenter({clientX: 100, clientY: 100});
assert(result.elements.gtip.textContent.includes('App 本体'));
assert(!result.elements.gtip.textContent.includes('个人文件、下载、照片'));
assert(result.segment('其他已统计目录').attrs['aria-label'].startsWith('其他已统计目录 5 B'));
assert(result.segment('未统计').attrs['aria-label'].startsWith('未统计 200 B'), 'known small directories cannot inflate unknown storage');
result.segment('未统计').events.focus();
assert(result.elements.gtip.textContent.includes('1 处无法读取'));
assert(result.elements.gtip.textContent.includes('完全磁盘访问权限'));
assert(!result.elements.gtip.hidden);
result.segment('未统计').events.keydown({key: 'Escape'});
assert(result.elements.gtip.hidden);
users.events.focus(); result.globalEvents.scroll(); assert(result.elements.gtip.hidden);
users.events.click(); users.events.blur(); assert(result.elements.gtip.hidden);
users.events.pointerenter({clientX: 100, clientY: 100}); users.events.pointerleave(); assert(result.elements.gtip.hidden);
result.context.showTip({clientX: 100, clientY: 100}, 'ordinary', 'value');
assert(!result.elements.gtip['has-description']);
assert.strictEqual(result.elements.gtip.children.length, 2, 'ordinary chart tooltips keep their compact contents');
result = fixture({volumes: false});
assert(result.segment('未统计（含系统）').attrs['aria-label'].includes('当前没有 APFS 卷信息'));
result = fixture({unknown: 0, small: 0});
assert(!result.segment('未统计'));
assert(!result.segment('其他已统计目录'));
assert(result.elements['bd-table'].textContent.includes('未统计0 B'), 'zero remains explicit in the data table');
result = fixture({roots: []});
assert.strictEqual(result.segments.length, 3);
console.log('Storage breakdown descriptions, accounting, keyboard access and viewport positioning passed.');
