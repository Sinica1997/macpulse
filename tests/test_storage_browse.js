// Exercise the production directory browser: sorting, scoped refresh, AI and navigation.
const assert = require('assert');
const fs = require('fs');
const vm = require('vm');
const path = require('path');
const template = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag=tag;this.children=[];this.attrs={};this.events={};this.style={};this.classList={toggle(){}};this._text='';this.clientWidth=800;this.clientHeight=192;this.offsetWidth=190;this.offsetHeight=120; }
  get textContent() {return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join('');}
  set textContent(value) {this._text=String(value);this.children=[];}
  append(...children) {for(const c of children){this.children.push(c);if(c instanceof Element)c.parent=this;}}
  replaceChildren(...children) {this.children=[];this._text='';this.append(...children);}
  setAttribute(key,value) {this.attrs[key]=value;}
  addEventListener(key,value) {this.events[key]=value;}
  remove() {if(this.parent)this.parent.children=this.parent.children.filter(c=>c!==this);}
  contains(target) {return this===target||this.children.some(c=>c instanceof Element&&c.contains(target));}
  querySelectorAll(selector) {const out=[];for(const c of this.children)if(c instanceof Element){if(c.tag===selector||selector.startsWith('.')&&c.className===selector.slice(1))out.push(c);out.push(...c.querySelectorAll(selector));}return out;}
  querySelector(selector) {return this.querySelectorAll(selector)[0];}
  getBoundingClientRect() {return {left:10,bottom:50};}
  focus() {this.focused=true;}
}
const ids={};
const el=id=>ids[id]||(ids[id]=new Element('div'));
const home='/Users/fixture', current=home+'/Documents';
const nodes=new Map([
  [current,{path:current,kb:300,file:false,d:{'7d':30},modified:1}],
  [current+'/large',{path:current+'/large',kb:200,file:false,d:{'7d':2},modified:10}],
  [current+'/fast',{path:current+'/fast',kb:100,file:false,d:{'7d':20},modified:20}],
]);
const kids=new Map([[current,[nodes.get(current+'/large'),nodes.get(current+'/fast')]]]);
const calls=[],scrolls=[],globalEvents={},headers=[];
const context={Node:Element,document:{createElement:tag=>new Element(tag),getElementById:el,body:new Element('body')},
  window:{getSelection:()=>'',scrollTo:(...args)=>scrolls.push(args)},
  addEventListener:(key,fn)=>{globalEvents[key]=fn;},setTimeout:()=>0,clearTimeout(){},
  innerWidth:1000,innerHeight:800,ROOT:'',IN_APP:true,D:{home,home_folders:[home+'/Documents',home+'/Downloads',home+'/Projects'],roots:[],latest:{total:1000,free:500},config:{min_dir_mb:10}},
  VOLS:null,nodes,kids,KB:1,state:{path:current,page:'browse',period:'7d',sort:'size'},
  aiCache:new Map(),aiJob:new Map(),aiRun:{active:false},pageAI:{browse:[]},
  native:(action,data)=>calls.push({action,data}),reveal:p=>calls.push({action:'reveal',data:p}),copyPath:p=>calls.push({action:'copy',data:p}),
  fmtB:n=>n+' B',fmtTime:n=>n+'时',fmtSpan:n=>n+'秒',shortPath:p=>p,baseName:p=>p.slice(p.lastIndexOf('/')+1),dirName:p=>p.slice(0,p.lastIndexOf('/')),
  icon:()=>new Element('svg'),cardHead:(title,options)=>{headers.push({title,options});const e=new Element('h2');e.textContent=title;return e;},
  actionBtns:()=>[],rowCls:()=>'',goneInfo:()=>null,hintMap:new Map(),
  deltaForNode:n=>n.d['7d'],selectedPeriod:()=>({label:'7 天',span:604800}),
  maxAbs:values=>Math.max(...values.map(Math.abs)),heatLegend:()=>new Element('div'),heatDelta:n=>n,
  aiHead:()=>new Element('th'),aiCell:()=>new Element('td'),
  histSeries:p=>[[1,1],[2,(nodes.get(p)||{}).kb||0]],spark:()=>new Element('svg'),deltaEl:n=>n,lineChart(){},
  infoTip:()=>new Element('button'),showTip(){},hideTip(){},aiAdviceText:a=>[a.what,a.detail,a.how].join('\n'),
  runPageAI:(...args)=>calls.push({action:'ai',data:args}),toast(){},openAI(){},
  fill:(host,...children)=>host.replaceChildren(...children),showPage:(p)=>{context.state.page=p;context.renderTree();},
};
vm.createContext(context);
const helpers=template.slice(template.indexOf('function h('),template.indexOf('const NS ='));
const mapTooltip=template.slice(template.indexOf('const gtip ='),template.indexOf('/* 说明气泡'));
const storage=template.slice(template.indexOf('const SYS_DATA ='),template.indexOf('function renderFiles('));
vm.runInContext(helpers+mapTooltip+storage,context);
context.renderTree();
assert(calls.filter(c=>c.action==='list').every(c=>c.data.known.length===0),'opening a folder recalculates every child, including scanned directories');
assert(headers.filter(row=>row.title==='空间分布').at(-1).options.cap.join(' · ').includes('正在读取'),'old snapshot totals are not presented as current occupancy');
context.window.mpListed(current,[{name:'large',dir:true,size:200,modified:10},{name:'fast',dir:true,size:100,modified:20}],null);context.renderTree();
const mapTiles=()=>el('storage-map-card').querySelector('.storage-map').querySelectorAll('button').map(c=>({title:c.attrs.title,style:c.style.cssText}));
const firstMap=mapTiles();
assert.strictEqual(firstMap.length,2,'completed live measurements produce actionable map tiles');
const trendNames=()=>el('tree-trend').querySelectorAll('.storage-trend-name').map(c=>c.textContent);
assert.deepStrictEqual(trendNames(),['large','fast']);
context.state.sort='delta';context.renderTree();
assert.deepStrictEqual(trendNames(),['fast','large'],'trend follows growth sort');
assert.deepStrictEqual(mapTiles(),firstMap,'treemap always uses current size');
context.state.sort='modified';context.renderTree();
assert.deepStrictEqual(trendNames(),['fast','large'],'trend follows modification sort');
assert(!el('storage-map-card').textContent.includes('Projects'),'space distribution contains only the treemap, without home folder shortcuts');
assert(!calls.some(c=>c.action==='list'&&c.data.path===home),'rendering a folder does not request unrelated home shortcuts');
const smallItems=[
  {name:'large',path:current+'/large',bytes:1e9},
  {name:'very-long-filename-that-cannot-fit-in-a-tiny-tile.txt',path:current+'/very-long-filename-that-cannot-fit-in-a-tiny-tile.txt',file:true,bytes:1},
  {name:'tiny-folder',path:current+'/tiny-folder',bytes:1}
];
context.renderStorageMap(smallItems,1e9+2,false);
const smallTiles=el('storage-map-card').querySelectorAll('button').filter(tile=>tile.className.includes('small'));
assert.strictEqual(smallTiles.length,2,'the fixture covers unnamed file and folder tiles');
for (const small of smallTiles) {
  const item=smallItems.find(item=>small.attrs.title.startsWith(item.name+'\n'));
  small.events.pointerenter({clientX:50,clientY:50});
  assert.strictEqual(el('gtip').children[0].textContent,item.name,'hover exposes the complete file or folder name');
  assert(el('gtip').textContent.includes('1 B')&&el('gtip').textContent.includes('%'));
  assert(el('gtip').textContent.includes(context.finderPath(item.path)),'hover includes the full display path');
  small.events.pointermove({clientX:70,clientY:60});
  assert.strictEqual(el('gtip').style.left,'84px','the tooltip follows the pointer');
  small.events.pointerleave();assert(el('gtip').hidden);
  small.events.focus({currentTarget:small});assert.strictEqual(el('gtip').hidden,false,'keyboard focus also reveals the name');
  small.events.keydown({key:'Escape'});assert(el('gtip').hidden);
  small.events.focus({currentTarget:small});small.events.blur();assert(el('gtip').hidden);
}
context.renderTree();
const browserMarkup=template.slice(template.indexOf('<section class="page" data-page="browse"'),template.indexOf('<section class="page" data-page="cleanup"'));
assert(browserMarkup.includes('空间增长情况'));
assert(browserMarkup.indexOf('id="sort"')<browserMarkup.indexOf('id="tree-trend"'),'growth sorting sits above the growth chart and legend');
assert(!template.includes('text: `满格 = 本页最大'));
assert(!el('browse-ai').textContent,'there is no duplicate bulk AI button');
context.aiCache.set(current,{what:'项目文件',detail:'包含工作文稿',how:'保留文稿，仅清理缓存',verdict:'caution'});
context.renderTree();
assert(el('folder-ai-summary').textContent.includes('部分清理'));
assert(el('folder-ai-summary').textContent.includes('保留文稿，仅清理缓存'));
assert(!el('folder-ai-summary').hidden);
context.runStorageAI();
assert(calls.some(c=>c.action==='ai'&&c.data[0]==='browse'));
assert(context.pageAI.browse.some(item=>item.p===current),'folder and children are analyzed together');
let prevented=false;
const tile=el('storage-map-card').querySelector('.storage-map').querySelector('button');
tile.events.contextmenu({preventDefault(){prevented=true;},stopPropagation(){},currentTarget:tile,clientX:50,clientY:50});
assert(prevented);
let menu=context.document.body.children[0];
assert(menu.textContent.includes('在 Finder 中打开'));
menu.children.find(c=>c.textContent==='在 Finder 中打开').events.click();
assert(calls.some(c=>c.action==='openFolder'&&c.data===current+'/large'));
tile.events.contextmenu({preventDefault(){},stopPropagation(){},currentTarget:tile,clientX:50,clientY:50});
menu=context.document.body.children[0];
menu.children.find(c=>c.textContent==='刷新当前文件夹').events.click();
assert.strictEqual(context.state.path,current,'refresh keeps the current directory');
assert(calls.filter(c=>c.action==='list').some(c=>c.data.path===current&&c.data.known.length===0),'refresh rereads sizes rather than reloading the document');
const latestMapCap=()=>headers.filter(row=>row.title==='空间分布').at(-1).options.cap.join(' · ');
context.window.mpListed(current,[{name:'fast',dir:true,size:80,modified:21}],null);context.renderTree();
assert(!el('tree-table').textContent.includes('large'),'an externally deleted or moved child disappears from the list');
assert(!mapTiles().some(row=>row.title.startsWith('large\n')),'removed children disappear from the treemap');
assert(latestMapCap().includes('占用 80 B'),'complete live totals replace the old parent snapshot');
assert(!mapTiles().some(row=>row.title.startsWith('其他文件与未统计')),'stale parent bytes do not become a synthetic remainder');
assert.strictEqual(context.pageAI.browse.find(item=>item.p===current+'/fast').kb,80,'current child size is used');
assert(el('tree-table').textContent.includes('20'),'surviving children keep historical growth metadata');
context.window.mpListed(current,[{name:'renamed',dir:true,size:90,modified:22}],null);context.renderTree();
assert(!el('tree-table').textContent.includes('fast'),'renaming or moving a child removes its old path');
assert(el('tree-table').textContent.includes('renamed'),'the new live member appears');
assert(latestMapCap().includes('占用 90 B'));
context.window.mpListed(current,[],null);context.renderTree();
assert(latestMapCap().includes('占用 0 B'),'an empty directory does not retain historical parent size');
assert(el('tree-table').textContent.includes('空文件夹'));
context.window.mpListed(current,[{name:'fast',dir:true,modified:23}],null);context.renderTree();
assert(latestMapCap().includes('正在计算 0/1 项'),'pending sizes show calculation progress rather than an old parent estimate');
assert(!el('tree-table').textContent.includes('100 B'),'pending children never inherit stale scan sizes');
assert(!template.includes('估计占用'));
assert(!template.includes('部分子目录使用上次扫描大小'));
const requestId=calls.filter(c=>c.action==='list').at(-1).data.requestId;
context.window.mpListSize(current,'fast',123,true,'stale-request');context.renderTree();
assert(latestMapCap().includes('正在计算 0/1 项'),'late callbacks from a previous refresh are ignored');
context.window.mpListSize(current,'fast',123,true,requestId);context.renderTree();
assert(latestMapCap().includes('占用 123 B'),'the fresh completed total is exact');
context.window.mpListSize(current,'fast',20,false,requestId);context.renderTree();
assert(latestMapCap().includes('可读取占用 ≥ 20 B'),'permission-limited data is never claimed to be a complete total');
context.window.mpListed(current,[],'无权限');context.renderTree();
assert(el('tree-table').textContent.includes('large'),'a failed directory read does not imply deletion');
assert(el('tree-table').textContent.includes('无法读取：无权限'));
assert(latestMapCap().includes('当前占用不可用'),'failed current reads do not expose historical bytes as current totals');
context.openDir(current+'/large');
assert.strictEqual(context.state.path,current+'/large');
assert.deepStrictEqual(scrolls,[],'entering a child never jumps to the treemap');
context.state.page='growth';
globalEvents.contextmenu({preventDefault(){},stopPropagation(){},currentTarget:context.window,clientX:50,clientY:50});
menu=context.document.body.children[0];
assert(menu.textContent.includes('刷新当前页面'));
menu.children.find(c=>c.textContent==='刷新当前页面').events.click();
assert(calls.some(c=>c.action==='refreshReport'),'page refresh delegates to state-preserving native reload');
let tooltip;
context.showTip=(...args)=>{tooltip=args;};
context.VERDICT={safe:{label:'可以删除',cls:'v-safe'},caution:{label:'谨慎删除',cls:'v-caution'},keep:{label:'不建议删除',cls:'v-keep'}};
vm.runInContext(template.slice(template.indexOf('function aiAdviceText('),template.indexOf('function aiPageBtn(')),context);
context.aiCache.set(current+'/large',{verdict:'keep',what:'工作文件',detail:'包含原始工程，不能整体删除',how:'仅在应用中管理缓存'});
const advice=context.aiCell(current+'/large',200,true).children[0];
assert.strictEqual(advice.textContent,'保留');
assert(advice.className.includes('storage-keep'));
advice.events.mouseenter({clientX:10,clientY:10});
assert(tooltip[3].includes('包含原始工程，不能整体删除'));
assert(tooltip[3].includes('仅在应用中管理缓存'),'hover includes detailed analysis and recommendation');
console.log('Storage growth sorting, chart scope, treemap without shortcuts, Chinese context menu, scoped refresh, AI summary and stable navigation passed.');
