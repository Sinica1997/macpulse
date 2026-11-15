// Load both application features into the same script scope, as the real report does.
// Loading them in separate VM snippets alone cannot detect a later declaration
// silently replacing a performance-page renderer.
const assert=require('assert'),fs=require('fs'),path=require('path'),vm=require('vm');
const template=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
function duplicatePageFunctions(source){
  const main=source.slice(source.indexOf('<script>')+8,source.lastIndexOf('</script>'));
  const counts=new Map();
  for(const [,name]of main.matchAll(/^(?:async )?function\s+([A-Za-z_$][\w$]*)\s*\(/gm))counts.set(name,(counts.get(name)||0)+1);
  return [...counts].filter(([,count])=>count>1).map(([name])=>name);
}
assert.deepStrictEqual(duplicatePageFunctions(template),[],
  'page functions share one report scope: duplicate declarations silently replace earlier renderers');

class Element{
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.events={};this.style={};this.dataset={};this.hidden=false;this.className='';this._text='';
    this.classList={add:name=>{this.className+=' '+name;}};}
  set textContent(value){this._text=String(value);this.children=[];}
  get textContent(){return this._text+this.children.map(child=>child instanceof Element?child.textContent:String(child)).join('');}
  append(...children){for(const child of children){if(child instanceof Element){child.remove();child.parent=this;}this.children.push(child);}}
  replaceChildren(...children){for(const child of this.children)if(child instanceof Element)child.parent=null;this.children=[];this._text='';this.append(...children);}
  setAttribute(name,value){this.attrs[name]=value;}
  addEventListener(name,callback){this.events[name]=callback;}
  insertBefore(child,before){child.remove();const index=this.children.indexOf(before);this.children.splice(index<0?this.children.length:index,0,child);child.parent=this;}
  remove(){if(this.parent){this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}}
}
const fixtureApp={path:'/Applications/Fixture Editor.app',name:'Fixture Editor',bundle_id:'org.fixture.editor'};
const fixtureProcess={pid:42,start:'1:0',name:'Fixture Editor',app_name:'Fixture Editor',app_path:fixtureApp.path,cpu:17,mem:123456789};
function exerciseRoutes(source){
  const hosts=new Map(['perf-tabs','perf-monitor','perf-apps','system-events','usage-card','apps-cleaner'].map(id=>[id,new Element('section')]));
  const context={Node:Element,document:{createElement:tag=>new Element(tag),getElementById:id=>hosts.get(id),
    querySelectorAll:()=>[hosts.get('apps-cleaner')]},
    window:{},setInterval(){},store:{get:(key,fallback)=>key==='mp-perf-tab'?'apps':fallback,set(){}},
    state:{page:'perf',ctab:'apps'},IN_APP:true,perf:{off:new Set(),last:{top:{sampled_at:100,processes:[fixtureProcess]}}},
    performanceArchive:{range:3600},performanceRetentionSeconds:()=>86400,syncPerformanceRetention(){},syncUsageHistory(){},
    renderTimeRange:()=>new Element('div'),fmtB:value=>value+' B',shortPath:value=>value,icon:()=>new Element('svg'),
    iconBtn:()=>new Element('button'),native(){},reveal(){},cleanupMinB:()=>100e6,hintsTotal:0,pathTotalBytes:()=>0,nodes:new Map(),KB:1024,openDeleted:null,
    renderHints(){},renderFiles(){},renderOpenDeleted(){},cli(){throw Error('route rendering must not invoke a destructive or AI operation');}};
  vm.createContext(context);
  const routesStart=source.indexOf('const PAGE_RENDER ='),routesEnd=source.indexOf('\n};',routesStart)+3;
  vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
    source.slice(source.indexOf('function fill('),source.indexOf('\n',source.indexOf('function fill(')))+
    source.slice(source.indexOf('/* ───────── 应用资源'),source.indexOf('function renderPerf()'))+
    source.slice(source.indexOf('/* ───────── 应用卸载'),source.indexOf('function renderHints('))+
    source.slice(routesStart,routesEnd),context);
  context.cardHead=(title,options)=>context.h('header',null,context.h('h2',{text:title}),options?.cap||'');
  context.pfSelect=(options,value,onchange)=>context.h('select',{onchange:event=>onchange(event.target.value)},options.map(([key,label])=>context.h('option',{value:key,text:label})));
  context.renderPerf=()=>context.renderPerformanceTabs();
  vm.runInContext('appCleaner.apps = '+JSON.stringify([fixtureApp]),context);

  vm.runInContext('PAGE_RENDER.perf()',context);
  const performance=hosts.get('perf-apps'),cleaner=hosts.get('apps-cleaner');
  assert(performance.textContent.includes('按 App 汇总'),'performance application renderer must display running application groups');
  assert(performance.textContent.includes('Fixture Editor'),'running application must be visible');
  assert(performance.textContent.includes('17.0% CPU'),'CPU values must be visible with the application');
  assert(!performance.hidden);assert(hosts.get('perf-monitor').hidden);
  assert.strictEqual(cleaner.textContent,'','opening performance applications cannot render the uninstaller');
  const performanceChildren=[...performance.children];

  context.state.page='applications';vm.runInContext('PAGE_RENDER.applications()',context);
  assert(cleaner.textContent.includes('我的应用'),'storage application route must display installed applications');
  assert(cleaner.textContent.includes('Fixture Editor'),'uninstaller must show the installed application');
  assert(cleaner.textContent.includes('org.fixture.editor'),'uninstaller must show installed application metadata');
  assert(!cleaner.textContent.includes('17.0% CPU'),'uninstaller cannot render live performance rows');
  assert.deepStrictEqual(performance.children,performanceChildren,'rendering the uninstaller cannot replace the performance application page');

  context.state.page='perf';vm.runInContext('PAGE_RENDER.perf()',context);
  assert(performance.textContent.includes('按 App 汇总'),'returning from the uninstaller must restore the running-app page');
  assert(cleaner.textContent.includes('org.fixture.editor'),'returning to performance must preserve the installed-app view');
}
exerciseRoutes(template);

// The old names reproduce the actual hoisting collision, proving the test
// catches the disappearing page instead of only checking preferred spelling.
const legacyCollision=template.replaceAll('renderPerformanceApplications','renderApplications').replaceAll('renderApplicationCleanerPage','renderApplications');
assert(duplicatePageFunctions(legacyCollision).includes('renderApplications'));
assert.throws(()=>exerciseRoutes(legacyCollision),/performance application renderer/);
console.log('Shared report function scope, performance/uninstaller routes and the original renderer-collision regression passed.');

const subscriptions=[];
const lifecycle={IN_APP:true,state:{page:'perf'},document:{visibilityState:'visible',addEventListener(){}},window:{},
  perf:{on:true,sent:'cpu,mem'},perfMetrics:()=>['cpu','mem'],native:(action,input)=>subscriptions.push({action,input}),syncUsageHistory(){}};
vm.createContext(lifecycle);
vm.runInContext(template.slice(template.indexOf('function perfWanted('),template.indexOf('window.mpPerf =')),lifecycle);
lifecycle.syncPerf();assert.strictEqual(subscriptions.length,0,'an unchanged browser state assumes the existing subscription is active');
// Native windowWillClose has already disabled the page subscription, but
// WebKit may leave visibilityState and the JS perf.on flag unchanged.
lifecycle.window.mpWindowShown();
assert.strictEqual(subscriptions.length,1,'reopening must resubscribe even without a visibilitychange event');
assert.deepStrictEqual(JSON.parse(JSON.stringify(subscriptions[0])),{action:'perf',input:{on:true,metrics:'cpu,mem'}});
lifecycle.state.page='overview';lifecycle.window.mpWindowShown();
assert.strictEqual(subscriptions.at(-1).input.on,true,'overview live data also resumes after reopening');
const previous=subscriptions.length;lifecycle.perfMetrics=()=>[];lifecycle.window.mpWindowShown();
assert.strictEqual(subscriptions.length,previous,'reopening cannot re-enable metrics the user disabled');
console.log('Native window reopening restores the application-page subscription without requiring a visibility event.');
