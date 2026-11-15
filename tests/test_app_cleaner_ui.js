// Exercise the production app cleaner with metadata fixtures and no filesystem/model writes.
const assert = require('assert'), fs = require('fs'), path = require('path'), vm = require('vm');
const source = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
new vm.Script(source.slice(source.indexOf('<script>') + 8, source.lastIndexOf('</script>')));
class Element {
  constructor(tag) { this.tag=tag; this.children=[]; this.attrs={}; this.events={}; this.style={}; this._text=''; this.disabled=false; this.scrollTop=0; }
  get textContent() { return this._text + this.children.map(c => c instanceof Element ? c.textContent : c).join(''); }
  set textContent(value) { this._text=String(value); this.children=[]; }
  append(...kids) { this.children.push(...kids); }
  replaceChildren(...kids) { this._text=''; this.children=[...kids]; }
  setAttribute(key, value) { this.attrs[key]=value; if(key==='disabled')this.disabled=true; }
  getAttribute(key) { return this.attrs[key] ?? null; }
  addEventListener(event, handler) { this.events[event]=handler; }
  querySelectorAll(selector) {
    const selectors=selector.split(',').map(value=>value.trim());
    const matches=element=>selectors.some(value=>{
      const attribute=value.match(/^\[([^=]+)="([^"]*)"\]$/);
      if(attribute)return element.attrs[attribute[1]]===attribute[2];
      if(value.startsWith('.'))return (element.className||'').split(' ').includes(value.slice(1));
      return value===element.tag;
    });
    return this.children.flatMap(child=>child instanceof Element?[...(matches(child)?[child]:[]),...child.querySelectorAll(selector)]:[]);
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0]; }
  contains(element) { return this===element||this.children.some(child=>child instanceof Element&&child.contains(element)); }
  focus() { context.document.activeElement=this; }
  setSelectionRange(start,end) { this.selectionStart=start;this.selectionEnd=end; }
  click() { if(!this.disabled)return this.events.click?.({target:this}); }
  change(checked) { this.checked=checked; if(!this.disabled)return this.events.change?.({target:this}); }
}
const hosts = {'apps-cleaner':new Element('section')};
const calls=[], reveals=[];
const fixtureApp={path:'/Applications/Example.app',name:'Example',bundle_id:'org.example.Example',version:'1.0'};
const file=(id,extra={})=>({id,path:'/fixture/'+id,name:id,kind:'缓存',bytes:4096,confidence:'high',evidence:['应用标识匹配'],can_select:true,default_selected:false,...extra});
let scan={ok:true,scan_id:'fixture-scan',app:fixtureApp,engine:{name:'Pearcleaner',revision:'7724df7111bff82ae243301cf701992ef05ecf19',sensitivity:'strict'},items:[
  file('app',{path:fixtureApp.path,kind:'应用',default_selected:true}),
  file('cache',{path:'/fixture/cache',default_selected:true,size_partial:true}),
  file('nested',{path:'/fixture/cache/child'}),
  file('shared',{shared:true,default_selected:true}),
  file('system',{protected:true,default_selected:true}),
  file('unknown',{can_select:false,default_selected:true})
],warnings:['一个位置没有访问权限'],truncated:true};
let trash={ok:false,cancelled:true}, listFailure=false, aiResponder;
const context={Node:Element,document:{createElement:tag=>new Element(tag),getElementById:id=>hosts[id]},IN_APP:true,
  shortPath:value=>value,fmtB:value=>value+' B',reveal:value=>reveals.push(value),
  icon:name=>{const el=new Element('svg');el.attrs['data-icon']=name;return el;},
  appIcon:(appPath,name)=>{const el=new Element('span');el.className='app-icon';el.attrs['data-app-icon']=appPath;return el;},
  cardHead:title=>{const e=new Element('h2');e.textContent=title;return e;},
  cli:async(args,input)=>{
    calls.push({args:[...args],input:input?JSON.parse(JSON.stringify(input)):undefined});
    if(args[1]==='apps-list')return listFailure?{ok:false,error:'列表读取失败'}:{ok:true,apps:[fixtureApp,{path:'/System/Applications/Notes.app',name:'备忘录',bundle_id:'com.apple.Notes',protected:true}]};
    if(args[1]==='apps-scan')return JSON.parse(JSON.stringify(scan));
    if(args[1]==='app-residue')return aiResponder(input);
    if(args[1]==='apps-trash')return JSON.parse(JSON.stringify(trash));
    throw Error('Unexpected CLI '+args.join(' '));
  }};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
  source.slice(source.indexOf('function fill('),source.indexOf('function fill(')+source.slice(source.indexOf('function fill(')).indexOf('\n'))+
  source.slice(source.indexOf('/* ───────── 应用卸载'),source.indexOf('function renderHints(')),context);
const flush=()=>new Promise(resolve=>setImmediate(resolve));
const button=(mode,label)=>hosts[mode+'-cleaner'].querySelectorAll('button').find(el=>el.textContent===label);
const checkbox=(mode,label)=>hosts[mode+'-cleaner'].querySelectorAll('input').find(el=>el.attrs['aria-label']===label);
const sensitivity=()=>hosts['apps-cleaner'].querySelectorAll('select').find(el=>el.attrs['aria-label']==='关联文件匹配范围');
const changeSensitivity=value=>{const select=sensitivity();select.value=value;select.focus();select.events.change({target:select});};
const state=mode=>vm.runInContext(`cleanerStates.${mode}`,context);
(async()=>{
  context.renderApplicationCleanerPage(); await flush();
  assert.strictEqual(calls.filter(call=>call.args[1]==='apps-list').length,1,'applications lazily load once');
  context.renderApplicationCleanerPage();await flush();assert.strictEqual(calls.length,1);
  assert(hosts['apps-cleaner'].textContent.includes('Example'));
  assert(hosts['apps-cleaner'].textContent.includes('我的应用')&&hosts['apps-cleaner'].textContent.includes('系统应用'),'application groups follow system paths');
  assert.strictEqual(hosts['apps-cleaner'].querySelectorAll('[data-app-icon="/Applications/Example.app"]').length,1,'application rows request the native application icon');
  const search=checkbox('apps','搜索已安装应用');search.value='org.example';search.events.input();
  assert(!hosts['apps-cleaner'].textContent.includes('备忘录'),'filter searches identifiers');
  assert.strictEqual(sensitivity().value,'strict','Pearcleaner strict matching is the default');
  assert.deepStrictEqual(sensitivity().children.map(option=>option.attrs.value),['strict','enhanced','deep']);
  assert(!checkbox('apps','搜索 Spotlight 内容索引'),'strict matching hides the content-index option');
  await context.scanCleaner('apps',fixtureApp);
  assert.deepStrictEqual(calls.at(-1).input,{path:fixtureApp.path,sensitivity:'strict',search_text_content:false});
  assert(hosts['apps-cleaner'].textContent.includes('Pearcleaner 规则 · 严格 · 7724df71'),'scan results identify the original rule engine and revision');
  assert.strictEqual(hosts['apps-cleaner'].querySelector('.ac-engine').attrs.title,'Pearcleaner · 7724df7111bff82ae243301cf701992ef05ecf19');
  changeSensitivity('enhanced');
  assert(!checkbox('apps','搜索 Spotlight 内容索引'),'enhanced matching hides the content-index option');
  assert.strictEqual(context.document.activeElement.getAttribute('data-cleaner-field'),'apps:sensitivity','changing matching scope keeps keyboard focus');
  await context.scanCleaner('apps',fixtureApp);
  assert.deepStrictEqual(calls.at(-1).input,{path:fixtureApp.path,sensitivity:'enhanced',search_text_content:false});
  changeSensitivity('deep');
  assert(!checkbox('apps','搜索 Spotlight 内容索引').disabled);
  assert.strictEqual(checkbox('apps','搜索 Spotlight 内容索引').checked,false,'deep matching does not implicitly enable content-index search');
  await context.scanCleaner('apps',fixtureApp);
  assert.deepStrictEqual(calls.at(-1).input,{path:fixtureApp.path,sensitivity:'deep',search_text_content:false});
  checkbox('apps','搜索 Spotlight 内容索引').change(true);
  await context.scanCleaner('apps',fixtureApp);
  assert.deepStrictEqual(calls.at(-1).input,{path:fixtureApp.path,sensitivity:'deep',search_text_content:true});
  changeSensitivity('strict');
  assert.strictEqual(state('apps').searchTextContent,false,'leaving deep mode clears content-index permission');
  assert(!checkbox('apps','搜索 Spotlight 内容索引'),'leaving deep mode removes the content-index option');
  state('apps').searchTextContent=true;
  scan.engine='Pearcleaner';scan.engine_revision='7724df7111bff82ae243301cf701992ef05ecf19';scan.sensitivity='strict';
  await context.scanCleaner('apps',fixtureApp);
  assert.strictEqual(calls.at(-1).input.search_text_content,false,'scan payload also enforces deep-only content-index searching');
  assert(hosts['apps-cleaner'].textContent.includes('Pearcleaner 规则 · 严格 · 7724df71'),'legacy engine strings and top-level revisions remain readable');
  assert(hosts['apps-cleaner'].textContent.includes('仅查询本机 Spotlight 已有索引'));
  assert.strictEqual(state('apps').selected.size,2,'shared, protected and unselectable files never default-select');
  assert(hosts['apps-cleaner'].textContent.includes('至少 4096 B')&&hosts['apps-cleaner'].textContent.includes('未统计完'),'partial row sizes show a lower bound');
  assert(hosts['apps-cleaner'].textContent.includes('已选 2 项 · 至少 8192 B'),'selected totals preserve partial-size status');
  assert(hosts['apps-cleaner'].textContent.includes('找到 6 项，至少 '),'scan totals preserve partial-size status');
  assert(hosts['apps-cleaner'].textContent.includes('仅为已统计到的下限'));
  assert(hosts['apps-cleaner'].textContent.includes('一个位置没有访问权限'));assert(hosts['apps-cleaner'].textContent.includes('不是完整结果'));
  assert(checkbox('apps','选择 shared').disabled);assert(checkbox('apps','选择 system').disabled);
  const fileSearch=checkbox('apps','搜索关联文件');
  fileSearch.value='cache';fileSearch.focus();fileSearch.setSelectionRange(2,4);fileSearch.events.input();
  assert.strictEqual(state('apps').search,'org.example','file search does not overwrite application search');
  assert.strictEqual(hosts['apps-cleaner'].querySelectorAll('.ac-item').length,2,'file search filters names and paths');
  assert.strictEqual(state('apps').selected.size,2,'filtering does not change selection');
  assert.strictEqual(context.document.activeElement.getAttribute('data-cleaner-field'),'apps:fileSearch','rendering keeps search focus');
  assert.strictEqual(context.document.activeElement.selectionStart,2);assert.strictEqual(context.document.activeElement.selectionEnd,4);
  const clearSearch=checkbox('apps','搜索关联文件');clearSearch.value='';clearSearch.events.input();
  button('apps','缓存').click();assert.strictEqual(hosts['apps-cleaner'].querySelectorAll('.ac-item').length,5,'kind filters scope the file list');
  button('apps','全部文件').click();
  const expanded=hosts['apps-cleaner'].querySelector('[data-cleaner-item="cache"]');expanded.open=true;expanded.events.toggle();
  hosts['apps-cleaner'].querySelector('[data-cleaner-scroll="apps"]').scrollTop=64;
  hosts['apps-cleaner'].querySelector('[data-cleaner-scroll="files"]').scrollTop=96;
  context.renderApplicationCleanerPage();
  assert.strictEqual(hosts['apps-cleaner'].querySelector('[data-cleaner-item="cache"]').open,true,'file evidence stays expanded across updates');
  assert.strictEqual(hosts['apps-cleaner'].querySelector('[data-cleaner-scroll="apps"]').scrollTop,64,'application list keeps its scroll position');
  assert.strictEqual(hosts['apps-cleaner'].querySelector('[data-cleaner-scroll="files"]').scrollTop,96,'file list keeps its scroll position');
  checkbox('apps','选择全部可清理项目').change(true);
  assert.strictEqual(state('apps').selected.size,3,'select-all excludes protected and shared files');
  assert.strictEqual(context.cleanerSelectionBytes(state('apps').scan.items.slice(0,3)),8192,'parent/child size is not counted twice');
  assert.strictEqual(context.cleanerSizeText([file('complete')]),'4096 B','complete totals do not display a lower-bound marker');
  assert.strictEqual(context.cleanerSizeText([file('parent',{path:'/fixture/parent'}),file('child',{path:'/fixture/parent/child',size_partial:true})]),'4096 B','a complete counted parent supersedes the uncounted partial child');
  const before=[...state('apps').selected];
  aiResponder=async input=>({ok:true,summary:'应用归属建议',suggestions:[{id:input.offset===0?'cache':'app',verdict:'keep',reason:'请核实数据用途',impact:'可能丢失设置'},{id:'invented',verdict:'safe'}],
    next_offset:input.offset===0?3:null,analyzed_count:1,total_count:6,model:'fixture'});
  await context.analyzeCleaner('apps');
  assert.deepStrictEqual([...state('apps').selected],before,'AI results never change selection');
  assert.strictEqual(state('apps').suggestions.size,2,'unknown IDs from the model are ignored');
  assert.deepStrictEqual(calls.filter(call=>call.args[1]==='app-residue').map(call=>call.input.offset),[0,3]);
  assert(hosts['apps-cleaner'].textContent.includes('AI：建议保留'));
  assert(hosts['apps-cleaner'].textContent.includes('不读取文档内容'));
  // Stop waits for the in-flight request, retains its result, then resumes from the next page.
  let resolveBatch;
  aiResponder=input=>input.offset===0?new Promise(resolve=>{resolveBatch=resolve;}):Promise.resolve({ok:true,suggestions:[{id:'app',verdict:'caution'}],next_offset:null,total_count:6});
  const running=context.analyzeCleaner('apps');await flush();
  button('apps','停止 AI 分析').click();assert(button('apps','正在停止…').disabled);
  resolveBatch({ok:true,suggestions:[{id:'cache',verdict:'safe'}],next_offset:3,total_count:6});await running;
  assert.strictEqual(state('apps').aiOffset,3);assert.strictEqual(state('apps').suggestions.size,1);
  await context.analyzeCleaner('apps');assert.strictEqual(state('apps').aiOffset,null);assert.strictEqual(state('apps').suggestions.size,2);
  await context.trashCleaner('apps');assert.strictEqual(state('apps').scan.items.length,6,'cancel preserves results');
  assert.strictEqual(calls.at(-1).input.scan_id,'fixture-scan');assert(!('paths' in calls.at(-1).input),'trash requests contain snapshot IDs, not paths');
  trash={ok:false,removed:['/fixture/cache'],errors:[{path:fixtureApp.path,error:'应用正在运行'}]};
  await context.trashCleaner('apps');
  assert(!state('apps').scan.items.some(item=>item.id==='cache'||item.id==='nested'),'partial success removes successful parent and nested rows');
  assert(hosts['apps-cleaner'].textContent.includes('应用正在运行'));assert(hosts['apps-cleaner'].textContent.includes('已将 1 项移到废纸篓'));
  assert(button('apps','重新扫描后分析 AI').disabled,'metadata analysis requires a fresh scan after files move');
  const revealButton=button('apps','在 Finder 中显示');revealButton.click();assert.strictEqual(reveals[0],fixtureApp.path);
  state('apps').scan=null;state('apps').error='';listFailure=true;
  await context.loadCleanerApps(true);assert(hosts['apps-cleaner'].textContent.includes('列表读取失败'));
  context.IN_APP=false;const count=calls.length;context.renderApplicationCleanerPage();await flush();
  assert.strictEqual(calls.length,count);assert(hosts['apps-cleaner'].textContent.includes('请在 MacPulse App 中'));
  console.log('Pearcleaner matching modes, local content-index controls, application search, scan selection, AI batching, protected items and trash results passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
