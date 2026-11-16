// Full monitor lists in the exported report must retain scroll and controls across samples.
const assert=require('assert'),fs=require('fs'),path=require('path'),vm=require('vm');
const template=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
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

console.log('Complete monitor lists, stable actions/scroll, I/O states and native termination requests passed.');
