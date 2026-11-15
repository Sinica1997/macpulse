// Exercise the production rule review without AI requests or writes to user settings.
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const source = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag = tag; this.children = []; this.attrs = {}; this.events = {}; this.style = {}; this._text = ''; }
  set textContent(value) { this._text = String(value); this.children = []; }
  get textContent() { return this._text + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  get childElementCount() { return this.children.filter(child => child instanceof Element).length; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = []; this._text = ''; this.append(...children); }
  setAttribute(key, value) { this.attrs[key] = value; if (key === 'hidden') this.hidden = true; }
  addEventListener(key, fn) { this.events[key] = fn; }
  querySelectorAll(tag) { return this.children.flatMap(c => c instanceof Element ? [...(c.tag === tag ? [c] : []), ...c.querySelectorAll(tag)] : []); }
  click() { if (!this.disabled && this.events.click) this.events.click(); }
  focus() {}
}
const elements = Object.fromEntries(['ai-title', 'ai-path', 'ai-body', 'ai-close', 'ai-footer', 'nav'].map(id => [id, new Element('div')]));
const suggestions = [
  {name: '工具缓存', path: '~/Library/Caches/Tool', category: '应用缓存', kb: 200000, hits: 1,
    examples: ['/Users/fixture/Library/Caches/Tool'], reason: '可重新生成', note: '通过工具清理'},
  {name: '构建缓存', path: '*/BuildCache', category: '开发工具', kb: 300000, hits: 2, reason: '可重新构建'}
];
const calls = [], messages = [];
let result = {ok: false, error: 'fixture failure'};
const context = {Node: Element, document: {createElement: tag => new Element(tag), getElementById: id => elements[id]},
  KB: 1024, aiToken: 0, aiDrawer: {hidden: true}, aiMask: {hidden: true}, aiConfigured: true, ruleForm: {},
  D: {config: {cleanup_min_mb: 100}, periods: {'1h': {}}, hints: []}, state: {period: '1h', page: 'cleanup'},
  icon: () => new Element('svg'), shortPath: p => p.replace('/Users/fixture', '~'),
  toast: msg => messages.push(msg),
  cli: async (args, input) => { calls.push({args, input}); return args[0] === 'ai' ? {ok: true, candidates: 8, suggestions} : result; }
};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('), source.indexOf('const NS =')) +
  source.slice(source.indexOf('function fill('), source.indexOf('function renderAIResult(')) +
  source.slice(source.indexOf('function baseName('), source.indexOf('const store =')) +
  source.slice(source.indexOf('function fmtB('), source.indexOf('const KB =')) +
  source.slice(source.indexOf('function closeAI('), source.indexOf("document.getElementById('ai-close')")) +
  source.slice(source.indexOf('function openRuleSuggest('), source.indexOf('const CLEANUP_PAGES =')), context);
const flush = () => new Promise(resolve => setImmediate(resolve));
const body = elements['ai-body'];
const button = prefix => body.querySelectorAll('button').find(el => el.textContent.startsWith(prefix));
const checks = () => body.querySelectorAll('input');
(async () => {
  context.openRuleSuggest(); await flush();
  assert(body.textContent.includes('本次拟新增 2 条清理规则'));
  assert(body.textContent.includes('匹配位置：~/Library/Caches/Tool'));
  assert(body.textContent.includes('清理方式：通过工具清理'));
  assert(checks().every(el => !el.checked));
  assert(button('保留并应用').disabled);
  assert(!calls.some(call => call.args[1] === 'hints-add'), 'generation alone never writes rules');
  button('全选').click(); assert(checks().every(el => el.checked));
  button('取消全选').click(); assert(checks().every(el => !el.checked));
  checks()[1].checked = true; checks()[1].events.change();
  assert(body.textContent.includes('将新增 1 条规则，跳过 1 条'));
  button('保留并应用').click();
  assert(checks().every(el => el.disabled));
  await flush();
  assert(body.textContent.includes('应用失败：fixture failure'));
  assert(checks()[1].checked && !checks()[0].checked, 'failed saves retain the exact selection');
  assert(!button('保留并应用').disabled);
  result = {ok: true, added: 1};
  button('保留并应用').click(); await flush();
  const writes = calls.filter(call => call.args[1] === 'hints-add');
  assert(writes.every(call => call.input.rules.length === 1 && call.input.rules[0].name === '构建缓存'));
  assert(context.aiDrawer.hidden);
  assert.strictEqual(context.ruleForm, null, 'applied rules invalidate the settings form');
  assert(messages[0].includes('已新增 1 条清理规则，跳过 1 条'));
  context.openRuleSuggest(); await flush();
  const before = calls.length;
  button('全部放弃').click(); await flush();
  assert.strictEqual(calls.length, before, 'discarding suggestions cannot save rules');
  assert(context.aiDrawer.hidden);
  assert.strictEqual(context.pathTotalBytes([['/cache', 100], ['/cache/child', 80], ['/other', 20], ['/other', 20]]), 120 * 1024);
  console.log('Rule review, explicit selection, failed-save recovery, discard and storage totals passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
