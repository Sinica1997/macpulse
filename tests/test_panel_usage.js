// Run the complete panel script: self usage must work independently of system cards.
const assert=require('assert'),fs=require('fs'),path=require('path'),vm=require('vm');
const source=fs.readFileSync(path.join(__dirname,'..','app/panel.html'),'utf8');
class Element {
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.style={};this.events={};this._text='';this.open=false;this.classList={toggle(){}};}
  append(...children){this.children.push(...children);}
  replaceChildren(...children){this.children=children;this._text='';}
  set textContent(value){this._text=String(value);this.children=[];}
  get textContent(){return this._text+this.children.map(child=>child instanceof Element?child.textContent:child).join('');}
  setAttribute(key,value){this.attrs[key]=value;}
  addEventListener(name,handler){this.events[name]=handler;}
  getBoundingClientRect(){return {left:0,width:314,height:480};}
}
let now=1700000000;
class Clock extends Date { constructor(...args){super(...(args.length?args:[now*1000]));} static now(){return now*1000;} }
const hosts=new Map([...source.matchAll(/id="([^"]+)"/g)].map(([,id])=>[id,new Element('div')]));
const posts=[],context={Node:Element,Date:Clock,ResizeObserver:class {observe(){}},
  document:{getElementById:id=>hosts.get(id),createElement:tag=>new Element(tag),createElementNS:(_,tag)=>new Element(tag),addEventListener(){}},
  window:{webkit:{messageHandlers:{macpulse:{postMessage:value=>posts.push(value)}}}}};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('<script>')+8,source.lastIndexOf('</script>')),context);
const plot=hosts.get('self-usage-chart'),status=hosts.get('self-usage-status'),usage=hosts.get('self-usage');
const curves=()=>plot.children.filter(node=>node.tag==='path');
const rows=()=>vm.runInContext('panelUsage.rows',context);
assert.strictEqual(posts.at(-1).action,'panelReady');
assert.strictEqual(hosts.get('self-usage-cpu').textContent,'—');
assert.strictEqual(usage.open,false,'self usage starts collapsed');
context.window.mpPanelInit({cards:[]},[]);
assert(hosts.get('mods').textContent.includes('未开启'),'all system cards may be disabled');
context.window.mpPanelUsageHistory([
  {t:now-700,cpu:99,mem:999e6},
  {t:now-20,cpu:1,mem:120e6,gap:true},
  {t:now-10,cpu:2,mem:140e6},
  {t:now-5,cpu:null,mem:145e6},
  {t:now+10,cpu:50,mem:200e6}
],{t:now,cpu:0,mem:150e6});
assert.strictEqual(rows().length,4,'the plot excludes expired and future records');
assert.strictEqual(hosts.get('self-usage-cpu').textContent,'0.0%','zero usage is a valid reading');
assert(hosts.get('self-usage-mem').textContent.includes('150'));
assert.strictEqual(curves().length,0,'collapsed sampling updates numbers without drawing hidden charts');
usage.open=true;usage.events.toggle();
assert.strictEqual(posts.at(-1).action,'panelSize','expanding resizes the native popover');
assert.deepStrictEqual(curves().map(node=>node.attrs['data-series']),['cpu','mem'],'both metrics share one SVG');
assert.strictEqual((curves()[0].attrs.d.match(/M/g)||[]).length,2,'unknown CPU breaks the CPU line');
assert.strictEqual((curves()[1].attrs.d.match(/M/g)||[]).length,1,'unknown CPU does not break valid memory');
assert(plot.children.some(node=>node.tag==='text'&&node.textContent.includes('%')));
assert(plot.children.some(node=>node.tag==='text'&&node.textContent.includes('MB')),'memory has its own byte axis');
assert(curves().every(node=>!node.attrs.d.includes('NaN')));
plot.events.pointermove({clientX:268});
assert(status.textContent.includes('CPU 0.0%')&&status.textContent.includes('内存 150'));
assert(plot.children.some(node=>node.attrs.class==='cursor'));
plot.events.pointerleave();assert(!plot.children.some(node=>node.attrs.class==='cursor'));
now+=40;context.window.mpPanelUsageSample({t:now,cpu:3,mem:160e6});
assert(rows().at(-1).gap,'a sampling interruption starts a new segment');
assert.strictEqual((curves()[1].attrs.d.match(/M/g)||[]).length,2);
now-=15;context.window.mpPanelUsageSample({t:now,cpu:null,mem:155e6});
assert.strictEqual(hosts.get('self-usage-cpu').textContent,'—','unknown CPU never displays as zero');
assert(rows().every(row=>row.t<=now),'clock rollback discards future points');
const before=rows().length;context.window.mpPanelUsageSample({t:NaN,cpu:1,mem:100});
assert.strictEqual(rows().length,before,'invalid samples do not corrupt the chart');
context.window.mpPanelUsageHistory(Array.from({length:900},(_,i)=>({t:now-450+i*.5,cpu:1,mem:120e6})),null);
assert.strictEqual(rows().length,360,'the compact panel bounds its rendering work');
usage.open=false;usage.events.toggle();
const hiddenPlot=plot.children;
now+=2;context.window.mpPanelUsageSample({t:now,cpu:4,mem:175e6});
assert.strictEqual(hosts.get('self-usage-cpu').textContent,'4.0%');
assert(hosts.get('self-usage-mem').textContent.includes('175'),'collapsed numbers remain live');
assert.strictEqual(plot.children,hiddenPlot,'closed charts do not redraw on each sample');
usage.open=true;usage.events.toggle();
assert.notStrictEqual(plot.children,hiddenPlot,'reopening draws the latest samples immediately');
context.window.mpPanelUsageHistory([],null);
assert.strictEqual(rows().length,0,'clearing native history clears the panel');
assert.strictEqual(hosts.get('self-usage-mem').textContent,'—');
assert(status.textContent.includes('CPU 左轴'));
console.log('One combined self-usage chart, independent collection, axes, hover, missing data, gaps, rollback and history reset passed.');
