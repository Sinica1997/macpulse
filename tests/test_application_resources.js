// Production data transforms and stable process controls, without native side effects.
const assert=require('assert'), fs=require('fs'), vm=require('vm'), path=require('path');
const template=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
class Element {
  constructor(tag) {this.tag=tag;this.children=[];this.attrs={};this.style={};this.events={};this.dataset={};this._text='';this.className='';this.hidden=false;
    this.classList={add:(...names)=>{this.className=[...new Set([...this.className.split(' ').filter(Boolean),...names])].join(' ');},remove:name=>{this.className=this.className.split(' ').filter(v=>v!==name).join(' ');}};}
  get isConnected(){return !!this.root||!!this.parent?.isConnected;}
  get lastElementChild(){return this.children.filter(c=>c instanceof Element).at(-1);}
  getClientRects(){return this.hidden?[]:[{}];}
  set textContent(value) {this._text=String(value);this.children=[];}
  get textContent() {return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join('');}
  append(...children) {for (const c of children) {if(c instanceof Element){c.remove();c.parent=this;}this.children.push(c);}}
  replaceChildren(...children){this.children.forEach(c=>{if(c instanceof Element)c.parent=null;});this.children=[];this._text='';this.append(...children);}
  insertBefore(node,before) {node.remove();const i=this.children.indexOf(before);this.children.splice(i<0?this.children.length:i,0,node);node.parent=this;}
  remove(){if(this.parent){this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}}
  setAttribute(k,v){this.attrs[k]=v;if(k==='hidden')this.hidden=true;}
  addEventListener(k,v){this.events[k]=v;}
}
const intervals=[],calls=[],saved=[],ranges=[],charts=[],requests=[],body=new Element('body');body.root=true;
const elements=new Map();
function findID(node,id){if(node.attrs.id===id)return node;for(const child of node.children){if(child instanceof Element){const found=findID(child,id);if(found)return found;}}return null;}
const context={Node:Element,document:{body,createElement:tag=>new Element(tag),visibilityState:'visible',
  getElementById:id=>elements.get(id)||findID(body,id)},window:{},setInterval:(callback,ms)=>intervals.push({callback,ms}),
  store:{get:(k,d)=>d,set:(k,v)=>saved.push([k,v])},IN_APP:false,icon:()=>new Element('svg'),native:(action,body)=>calls.push({action,body}),
  perf:{off:new Set()},fmtB:v=>String(v),performanceRetentionSeconds:()=>7*86400,PCOL:{cpu:'red',mem:'blue'},
  pfBtn:(text,onclick)=>context.h('button',{text,onclick}),
  renderTimeRange:options=>{const el=new Element('div');ranges.push({el,options});return el;},
  liveChart:(host,series,options)=>{const chart={host,series,options,draws:0,draw(){this.draws++;}};charts.push(chart);return chart;},
  state:{page:'perf'},showPage:page=>{context.state.page=page;},D:{config:{notify:true,notify_app_alerts:true}},
  cli:(args,input)=>new Promise(resolve=>requests.push({args,input,resolve}))};
vm.createContext(context);
vm.runInContext(template.slice(template.indexOf('function h('),template.indexOf('const NS ='))+
  template.slice(template.indexOf('/* ───────── 应用资源'),template.indexOf('function renderPerf()')),context);
const row={pid:42,start:'1:0',name:'Tool',cpu:5,mem:100,app_path:'/Applications/Tool.app',app_name:'Tool'};
const sample=(t,rows)=>context.observeApplicationMemory({sampled_at:t,processes:rows});
sample(100,[row]);assert.strictEqual(context.memoryGrowth(row),null);
sample(103,[{...row,mem:150}]);assert.strictEqual(context.memoryGrowth({...row,mem:150}),50);
sample(103,[{...row,mem:900}]);assert.strictEqual(context.memoryGrowth({...row,mem:150}),50,'repeated samples cannot reset the baseline');
sample(106,[{...row,start:'2:0',mem:200}]);assert.strictEqual(context.memoryGrowth({...row,start:'2:0',mem:200}),null,'PID reuse starts a fresh observation');
sample(200,[row]);assert.strictEqual(context.memoryGrowth(row),null,'a collection gap resets observation');
for(let t=203;t<=900;t+=3)sample(t,[{...row,mem:t}]);
assert.strictEqual(context.memoryGrowth({...row,mem:899}),600,'only the last ten minutes remain');
const groups=context.applicationGroups([row,{...row,pid:43,cpu:2,mem:50},{...row,pid:44,app_path:undefined,app_name:undefined}]);
assert.strictEqual(groups.length,2);assert.strictEqual(groups[0].mem,150);assert.strictEqual(groups[0].cpu,7);
const host=new Element('div');context.updateApplicationTable(host,[row]);
const original=host._processTable.rows.get('42:1:0'), button=original.tr.children.at(-1).children[0];
context.updateApplicationTable(host,[{...row,mem:200}]);
assert.strictEqual(host._processTable.rows.get('42:1:0').tr,original.tr,'samplings preserve row identity and button focus');
assert.strictEqual(original.mem.textContent,'200');button.events.click();
assert.deepStrictEqual(JSON.parse(JSON.stringify(calls[0])),{action:'killProcess',body:{pid:42,name:'Tool',start:'1:0'}});
context.updateApplicationTable(host,[{...row,start:'2:0'}]);assert.strictEqual(host._processTable.rows.has('42:1:0'),false);
vm.runInContext(template.slice(template.indexOf('function storageRectangles('),template.indexOf('function renderStorageMap(')),context);
const rectangles=context.storageRectangles([{bytes:50},{bytes:30},{bytes:20},{bytes:0},{bytes:null}],100,40);
assert.strictEqual(rectangles.length,3);
rectangles.forEach(r=>{assert(Math.abs(r.w*r.h-r.bytes/100*4000)<1e-7);assert(r.x>=0&&r.y>=0&&r.x+r.w<=100.00001&&r.y+r.h<=40.00001);});
for(let i=0;i<rectangles.length;i++)for(let j=i+1;j<rectangles.length;j++){
 const a=rectangles[i],b=rectangles[j];assert(Math.min(a.x+a.w,b.x+b.w)-Math.max(a.x,b.x)<1e-7 || Math.min(a.y+a.h,b.y+b.h)-Math.max(a.y,b.y)<1e-7,'rectangles cannot overlap');
}
console.log('Application grouping, memory windows, PID reuse, stable controls and treemap areas passed.');

async function checkApplicationHistory(){
  context.IN_APP=true;
  body.append(host);
  const current=host._processTable.rows.get('42:2:0');
  const toggle=current.tr.children[0].children[0];
  assert.strictEqual(current.historyRow.hidden,true);
  toggle.events.click();
  assert.strictEqual(current.historyRow.hidden,false,'clicking a process opens its application history');
  assert.strictEqual(toggle.attrs['aria-expanded'],'true');
  assert.strictEqual(requests.length,1);
  assert.deepStrictEqual(Array.from(requests[0].args),['app','perf-app-history']);
  assert.strictEqual(requests[0].input.app_key,row.app_path,'helper processes use the parent application history');
  assert.strictEqual(requests[0].input.seconds,3600);
  assert.strictEqual(charts.length,2);
  requests.shift().resolve({ok:true,samples:[{t:100,first_t:95,cpu:20,mem:500,cpu_peak:70,mem_peak:900,gap:true}]});
  await new Promise(setImmediate);
  assert.strictEqual(charts[0].options.samples()[0].cpu.total,20);
  assert.strictEqual(charts[0].options.samples()[0].peaks['cpu.total'],70);
  assert.strictEqual(charts[1].options.samples()[0].mem.used,500);
  assert.strictEqual(charts[1].options.samples()[0].gap,true);
  const firstHistory=current.historyRow;
  context.updateApplicationTable(host,[{...row,start:'2:0',mem:300}]);
  assert.strictEqual(host._processTable.rows.get('42:2:0').historyRow,firstHistory,'sampling preserves the expanded history');
  assert.strictEqual(firstHistory.hidden,false);
  ranges.at(-1).options.onChange(86400);
  assert.strictEqual(requests.length,1,'changing the time range queries immediately, bypassing the refresh cache');
  assert.strictEqual(requests[0].input.seconds,86400);
  assert.deepStrictEqual(saved.at(-1),['mp-app-history-range',86400]);
  assert.strictEqual(charts.at(-1).options.range(),86400);
  requests.shift().resolve({ok:true,samples:[]});
  await new Promise(setImmediate);
  const duplicateHost=new Element('div');body.append(duplicateHost);
  context.renderApplicationHistory(duplicateHost,row.app_path);
  assert.strictEqual(requests.length,0,'opening another view shares the recent application query');
  const rangeCount=ranges.length;
  ranges.at(-1).options.onChange(172800);
  assert.strictEqual(ranges.length,rangeCount+2,'all open views of an application rebuild their selectors together');
  assert.strictEqual(requests.length,1,'views of the same application share a pending request');
  const pending=requests.shift();
  assert.strictEqual(pending.input.seconds,172800);
  ranges.at(-1).options.onChange(3600);
  assert.strictEqual(requests.length,0,'a changed range queues behind the current request');
  pending.resolve({ok:true,samples:[{t:100,cpu:99,mem:999}]});
  await new Promise(setImmediate);
  assert.strictEqual(requests.length,1);
  assert.strictEqual(requests[0].input.seconds,3600,'only the latest range is queried after a pending request finishes');
  assert.strictEqual(charts.at(-1).options.samples().length,0,'a response for the old range cannot overwrite the new empty chart');
  requests.shift().resolve({ok:true,samples:[{t:200,cpu:2,mem:20}]});
  await new Promise(setImmediate);
  assert.strictEqual(charts.at(-1).options.samples()[0].cpu.total,2);
  toggle.events.click();
  assert.strictEqual(current.historyRow.hidden,true);
  assert.strictEqual(toggle.attrs['aria-expanded'],'false');
  context.window.mpShowApplication('/Applications/Stopped.app');
  assert.strictEqual(vm.runInContext('applications.selected',context),'/Applications/Stopped.app','notification navigation retains stopped application identity');
  assert.strictEqual(vm.runInContext('applications.page',context),'apps');
  console.log('Application history expansion, stable sampling, chart data, range refresh and notification navigation passed.');

  const eventList=new Element('div');body.append(eventList);
  const event=(id,kind,value)=>({id,kind,value,ts:Date.now()/1000-1,title:kind,message:kind,
    app_key:kind.startsWith('application_')?row.app_path:null,processes:[]});
  context.performanceArchive={range:3600,events:[event(1,'application_cpu',82.3),event(2,'application_memory',4.5),
    event(3,'application_disk',60),event(4,'application_network',12),event(5,'cpu',95),event(6,'directory_growth',5)],
    eventUI:eventList,eventSummary:null,loaded:1};
  context.performanceChartRows=()=>[];
  vm.runInContext(template.slice(template.indexOf('const openPerformanceEvents='),template.indexOf('async function refreshPerformanceArchive(')),context);
  context.drawSystemEvents();
  assert.deepStrictEqual(eventList.children.map(group=>group.attrs['aria-label']),
    ['应用 · CPU','应用 · 内存','应用 · 磁盘','应用 · 网络','系统 · CPU','目录增长']);
  const formats=[['application_cpu',82.3,'82.3%'],['application_memory',4.5,'4.5 GB'],['application_disk',60,'60.0 MB/s'],
    ['application_network',12,'12.0 MB/s'],['temperature',92,'92°C'],['memory',4,'严重']];
  for(const [kind,value,expected]of formats)assert.strictEqual(context.performanceEventValue({kind,value}),expected);
  context.D.config.notify_app_alerts=false;
  context.window.mpPerformanceEvent(event(7,'application_cpu',99));
  assert.strictEqual(findID(body,'application-alert-banner'),null,'muting banners still records the event');
  assert.strictEqual(context.performanceArchive.events[0].id,7);
  context.D.config.notify_app_alerts=true;
  context.window.mpPerformanceEvent(event(8,'application_network',99));
  assert.strictEqual(findID(body,'application-alert-banner'),null,'application notifications use macOS banners, never an HTML overlay');
  assert.strictEqual(context.performanceArchive.events[0].id,8,'enabled native notifications still update the event list');
  assert.strictEqual(vm.runInContext('applications.selected',context),'/Applications/Stopped.app','receiving an event cannot change the application the user is viewing');
  context.window.mpPerformanceEvent(event(8,'application_network',100));
  assert.strictEqual(context.performanceArchive.events.filter(item=>item.id===8).length,1,'event updates replace their previous value');
  assert.strictEqual(context.performanceArchive.events[0].value,100);
  assert.strictEqual(context.performanceArchive.loaded,0,'events invalidate the archive query cache');
  console.log('Anomaly categories, metric units, event updates and native-only notification presentation passed.');
}

checkApplicationHistory().catch(error=>{console.error(error);process.exitCode=1;});
