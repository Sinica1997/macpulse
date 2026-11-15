// Full monitor lists must retain scroll/controls while the compact panel stays at five.
const assert=require('assert'),fs=require('fs'),path=require('path'),vm=require('vm');
const template=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
const panel=fs.readFileSync(path.join(__dirname,'..','app/panel.html'),'utf8');
class Element {
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.dataset={};this.style={};this.events={};this.scrollTop=0;this._text='';}
  append(...nodes){for(const node of nodes){if(node instanceof Element){node.remove();node.parent=this;}this.children.push(node);}}
  replaceChildren(...nodes){for(const node of this.children)if(node instanceof Element)node.parent=null;this.children=[];this._text='';this.append(...nodes);}
  insertBefore(node,before){node.remove();const index=this.children.indexOf(before);this.children.splice(index<0?this.children.length:index,0,node);node.parent=this;}
  remove(){if(this.parent){this.parent.children.splice(this.parent.children.indexOf(this),1);this.parent=null;}}
  set textContent(value){this._text=String(value);this.children=[];}
  get textContent(){return this._text+this.children.map(node=>node instanceof Element?node.textContent:node).join('');}
  get firstChild(){return this.children[0];}
  setAttribute(key,value){this.attrs[key]=value;if(key==='data-panel-app-icon')this.dataset.panelAppIcon=value;}
  addEventListener(event,handler){this.events[event]=handler;}
}
const calls=[],context={Node:Element,document:{createElement:tag=>new Element(tag)},window:{},
  setInterval:()=>0,
  store:{get:(key,fallback)=>fallback},IN_APP:false,icon:()=>new Element('svg'),
  native:(action,body)=>calls.push({action,body}),perf:{off:new Set()},fmtB:String};
vm.createContext(context);
vm.runInContext(template.slice(template.indexOf('function h('),template.indexOf('const NS ='))+
  template.slice(template.indexOf('/* ───────── 应用资源'),template.indexOf('function renderPerf()'))+
  template.slice(template.indexOf('const openMetricProcesses='),template.indexOf('// 性能卡片里各项统计')),context);
const rows=Array.from({length:145},(_,i)=>({pid:i+1,start:'1:0',name:'Process '+i,cpu:i,mem:i*100,
  disk_read:i,disk_write:i*2,net_in:i*3,net_out:i}));
const top={processes:rows,cpu:rows.slice(0,6),mem:rows.slice(0,6)};
let sorted=context.metricProcessRows(top,'cpu');
assert.strictEqual(sorted.length,145,'the dashboard uses all process rows rather than the six-row ranking');
assert.strictEqual(sorted[0].pid,145);
const host=new Element('div');
context.procBlock(host,'cpu',sorted,row=>row.cpu+'%','CPU');
const table=host._metricTable,original=table.rows.get('145:1:0'),button=original.tr.children.at(-1).children[0];
assert.strictEqual(table.body.children.length,145);
table.scroll.scrollTop=124;
const next=rows.map(row=>({...row,cpu:146-row.pid}));
context.procBlock(host,'cpu',context.metricProcessRows({processes:next},'cpu'),row=>row.cpu+'%','CPU');
assert.strictEqual(host._metricTable,table,'samplings retain the scroll container');
assert.strictEqual(table.scroll.scrollTop,124,'sorting cannot jump the viewport back to the top');
assert.strictEqual(table.rows.get('145:1:0').tr,original.tr,'live values retain each process row');
assert.strictEqual(table.rows.get('145:1:0').tr.children.at(-1).children[0],button,'live values retain action controls');
button.events.click();
assert.deepStrictEqual(JSON.parse(JSON.stringify(calls.at(-1))),{action:'killProcess',body:{pid:145,name:'Process 144',start:'1:0'}});
context.procBlock(host,'cpu',[{...rows[144],start:'2:0'}],row=>row.cpu+'%','CPU');
assert(!table.rows.has('145:1:0'),'a reused PID must discard the old process control');
assert(table.rows.has('145:2:0'));
const network=[{...rows[0],net_in:null,net_out:null},{...rows[1],net_in:0,net_out:0},{...rows[2],net_in:10,net_out:20}];
assert.strictEqual(context.processMetricValue(network[0],'net'),null,'unavailable data cannot become zero');
assert.deepStrictEqual(Array.from(context.metricProcessRows({processes:network},'net'),row=>row.pid),[3,2,1]);
const card={procDetails:{open:false},procCount:new Element('span'),procs:new Element('div')};
context.updateIOProcesses(card,'net',{processes:network,net_supported:true});
assert.strictEqual(card.procs._metricTable,undefined,'collapsed I/O lists do not rebuild hidden rows');
card.procDetails.open=true;
context.updateIOProcesses(card,'net',{processes:network,net_supported:true});
assert.strictEqual(card.procs._metricTable.rows.size,3);
assert.strictEqual(card.procCount.textContent,'全部 3 个进程');
assert.strictEqual(card.procs._metricTable.status.textContent,'3 个进程 · 2 个提供网络读数 · 按合计速率排序',
  'the count must distinguish visible process identities from processes with network measurements');
assert.deepStrictEqual(Array.from(card.procs._metricTable.rows.get('1:1:0').values,cell=>cell.textContent),['—','—']);
context.updateIOProcesses(card,'net',{processes:network,net_supported:false,net_reason:'当前用户没有可读的连接统计'});
assert.strictEqual(card.procs._metricTable.status.textContent,'当前用户没有可读的连接统计');
assert.deepStrictEqual(Array.from(context.metricProcessRows({gpu:[{pid:1,gpu_ms:2},{pid:2,gpu_ms:8}]},'gpu'),row=>row.pid),[2,1]);
const emptyHost=new Element('div');
context.procBlock(emptyHost,'cpu',[],row=>row.cpu+'%','CPU');
const emptyTable=emptyHost._metricTable;
assert.strictEqual(emptyTable.body.children.length,1);
context.procBlock(emptyHost,'cpu',rows.slice(0,2),row=>row.cpu+'%','CPU');
assert.strictEqual(emptyTable.body.children.length,2,'the waiting row disappears when process data arrives');
assert.strictEqual(emptyTable.empty,null);
context.procBlock(emptyHost,'cpu',[],row=>row.cpu+'%','CPU');
assert.strictEqual(emptyTable.body.children.length,1,'an empty update removes prior processes before showing one waiting row');
assert.strictEqual(emptyTable.rows.size,0);
context.procBlock(emptyHost,'cpu',rows.slice(0,1),row=>row.cpu+'%','CPU');
assert.strictEqual(emptyTable.body.children.length,1);
assert.strictEqual(emptyTable.rows.size,1);
const navigation=[],toasts=[],destination={scrollIntoView:options=>navigation.push(options)},disabledDetails={open:false};
context.showPage=page=>navigation.push(page);context.toast=message=>toasts.push(message);
context.requestAnimationFrame=callback=>callback();context.store.set=()=>{};
context.document.getElementById=()=>destination;context.perf.ui={net:{procDetails:disabledDetails}};
context.perf.off.add('net');context.window.mpShowMetric('net');
assert(context.perf.off.has('net'),'opening a metric must not silently enable a disabled collector');
assert.strictEqual(disabledDetails.open,false);
assert.strictEqual(navigation[0],'perf');assert.strictEqual(toasts.length,1);
context.perf.off.delete('net');context.window.mpShowMetric('net');
assert.strictEqual(disabledDetails.open,true,'an enabled I/O metric opens its process disclosure');

const posts=[],panelNodes=[],feedback=new Element('p'),panelContext={Node:Element,
  document:{createElement:tag=>{const node=new Element(tag);panelNodes.push(node);return node;},
    querySelectorAll:()=>panelNodes.filter(node=>'panelAppIcon' in node.dataset),getElementById:()=>feedback},
  window:{},hist:[],ui:{cpu:{},net:{}},
  C:{cpu:'blue',net:'blue'},ICONS:{cpu:'',net:''},TITLES:{cpu:'CPU',net:'网络'},expanded:new Set(),reportSize:()=>{},
  post:(action,body)=>posts.push({action,body}),sv:tag=>new Element(tag),fmtB:String,rate:value=>String(value)+'/s'};
vm.createContext(panelContext);
vm.runInContext(panel.slice(panel.indexOf('function h('),panel.indexOf('function sv('))+
  panel.slice(panel.indexOf('function module('),panel.indexOf('function summaryValue(')),panelContext);
const cpuModule=panelContext.module('cpu',new Element('div'));
const panelCPU=sorted.map((row,i)=>i===0?{...row,app_path:'/Applications/Example.app',app_name:'Example'}:row);
panelContext.updatePanelProcesses({cpu:panelCPU},'cpu');
const cpuHost=panelContext.ui.cpu.processes;
assert.strictEqual(cpuHost._processTable.body.children.length,5,'each panel section shows five ranked processes');
assert(cpuHost.textContent.includes('Process 144')&&!cpuHost.textContent.includes('Process 139'));
const link=cpuModule.children[1].children.at(-1).children[0];link.events.click();
assert.deepStrictEqual(JSON.parse(JSON.stringify(posts)),[{action:'openPerf',body:{metric:'cpu'}}]);
panelContext.module('net',new Element('div'));
panelContext.updatePanelProcesses({net:network},'net');
const netCells=panelContext.ui.net.processes._processTable.body.children[0].children;
assert.deepStrictEqual(Array.from(netCells.slice(1,3),cell=>cell.textContent),['—','—'],
  'the panel distinguishes unavailable network counters from zero');
const panelRow=cpuHost._processTable.rows.get('145:1:0'),killButton=panelRow.button;
assert.strictEqual(killButton.className,'panel-kill');
assert.strictEqual(killButton.textContent,'结束');assert.strictEqual(killButton.disabled,false);
const refreshed=panelCPU.map(row=>({...row,cpu:row.cpu+.5}));
panelContext.hist=[{top:{cpu:refreshed,net:network}}];
panelContext.updatePanelProcesses(panelContext.hist[0].top,'cpu');
assert.strictEqual(cpuHost._processTable.rows.get('145:1:0').button,killButton,'panel sampling retains the red action control');
killButton.events.click();
assert.deepStrictEqual(JSON.parse(JSON.stringify(posts.at(-1))),{action:'killProcess',body:{pid:145,name:'Process 144',start:'1:0'}},
  'panel actions carry the exact displayed process identity to the native confirmation');
assert.strictEqual(killButton.disabled,true,'the submitted process stays disabled while awaiting confirmation');
panelContext.window.mpKillResult('Process 144',false,'已取消');
assert.strictEqual(killButton.disabled,false);assert.strictEqual(feedback.textContent,'已取消');
panelContext.updatePanelProcesses({cpu:[{...panelCPU[0],start:undefined}]},'cpu');
const unknown=cpuHost._processTable.rows.get('145:').button;
assert.strictEqual(unknown.disabled,true,'a process without a start identity cannot be terminated');
const beforeUnknown=posts.length;unknown.events.click();assert.strictEqual(posts.length,beforeUnknown);
async function checkPanelIcons() {
  await Promise.resolve();
  const firstRequests=posts.filter(call=>call.action==='processIcons');
  assert(firstRequests.some(call=>call.body.paths.includes('/Applications/Example.app')),'panel icons request a known bundle path');
  assert(firstRequests.every(call=>call.body.paths.length+call.body.names.length<=64));
  panelContext.window.mpProcessIcons({'/Applications/Example.app':'data:image/png;base64,example'});
  const appBoxes=panelNodes.filter(node=>node.dataset.panelAppIcon==='/Applications/Example.app');
  assert(appBoxes.length>0);assert(appBoxes.every(box=>box.children[0].tag==='img'));
  const cached=panelContext.panelAppIcon({app_path:'/Applications/Example.app',name:'Example'});
  assert.strictEqual(cached.children[0].attrs.src,'data:image/png;base64,example');
  const before=posts.length;
  for(let i=0;i<130;i++)panelContext.panelAppIcon({name:'Installed App '+i});
  await Promise.resolve();
  assert.deepStrictEqual(posts.slice(before).map(call=>call.body.names.length),[64,64,2],'panel icon requests respect native batching limits');
  console.log('Complete monitor lists, stable actions/scroll, I/O states, five-process panel, icons and native termination requests passed.');
}
checkPanelIcons().catch(error=>{console.error(error);process.exitCode=1;});
