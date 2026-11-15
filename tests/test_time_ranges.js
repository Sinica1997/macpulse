// Range validation and out-of-order native reads use the production helpers.
const assert=require('assert'),fs=require('fs'),vm=require('vm'),path=require('path');
const source=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
class Element {
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.events={};this._text='';this.style={};}
  append(...v){this.children.push(...v);}
  set textContent(v){this._text=String(v);this.children=[];}
  get textContent(){return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join('');}
  setAttribute(k,v){this.attrs[k]=v;if(k==='hidden')this.hidden=true;}
  addEventListener(k,v){this.events[k]=v;}
  querySelectorAll(tag){return this.children.flatMap(c=>c instanceof Element?[...(c.tag===tag?[c]:[]),...c.querySelectorAll(tag)]:[]);}
  setCustomValidity(v){this.invalid=v;} reportValidity(){this.reported=true;} focus(){} select(){}
}
const calls=[],reads=[];
const context={Node:Element,document:{createElement:t=>new Element(t)},state:{period:'custom',customDays:5},IN_APP:true,
  D:{periods:{'1h':{span:3600}},culprits:{'1h':[]}},renderPage:()=>{},
  cli:(args,input)=>new Promise(resolve=>reads.push({args,input,resolve}))};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
  source.slice(source.indexOf('const PERIODS ='),source.indexOf('const PIDX ='))+
  source.slice(source.indexOf('let customPeriod ='),source.indexOf('function periodFrom('))+
  source.slice(source.indexOf('function renderTimeRange('),source.indexOf('function diskBaseline(')),context);
const flush=()=>new Promise(resolve=>setImmediate(resolve));
const response=days=>({ok:true,period:{label:`${days} 天`,span:days*86400},delta:{'/fixture':days},culprits:[]});
(async()=>{
  const view=context.renderTimeRange({value:3600,maxDays:7,onChange:(...v)=>calls.push(v)});
  const select=view.querySelectorAll('select')[0],input=view.querySelectorAll('input')[0],button=view.querySelectorAll('button')[0];
  assert.strictEqual(select.value,'3600','the first preset must remain selected');
  assert(!select.children.some(o=>o.attrs.value==null||o.attrs.value===null));
  assert(!select.children.some(o=>o._text==='全部'||o._text==='30 天'));
  select.value='custom';select.events.change({target:select});
  for(const value of ['0','8','1.5','NaN','']){input.value=value;button.events.click();assert(input.invalid,`invalid day ${value} rejected`);}
  assert.strictEqual(calls.length,0);
  input.value='6';button.events.click();assert.deepStrictEqual(calls[0],[6*86400,true]);
  context.loadCustomPeriod();assert.strictEqual(reads.length,1);reads[0].resolve(response(5));await flush();
  assert.strictEqual(context.selectedPeriod().span,5*86400);
  context.state.customDays=6;context.loadCustomPeriod();assert.strictEqual(reads.length,2);
  context.state.customDays=5;context.loadCustomPeriod();reads[1].resolve(response(6));await flush();
  assert.strictEqual(reads.length,3,'returning to a previous custom range while another read runs must reload');
  reads[2].resolve(response(5));await flush();assert.strictEqual(context.deltaForNode({path:'/fixture'}),5);
  context.state.customDays=9;context.loadCustomPeriod();context.state.period='1h';reads[3].resolve(response(9));await flush();
  assert.strictEqual(context.selectedPeriod().span,3600,'a stale custom response cannot replace a preset');
  context.latestTs=100000+8*86400;context.KB=1024;
  context.dirName=p=>p.slice(0,p.lastIndexOf('/'))||'/';
  context.nodes=new Map([['/fixture',{kb:1300}],['/fixture/data',{kb:300}],['/fixture/secret',{kb:1000}],['/newscope',{kb:900}]]);
  context.D={snap_ts:[100000,context.latestTs],roots:['/fixture','/newscope'],config:{min_growth_mb:.01},
    snap_scopes:[{roots:['/fixture'],denied:['/fixture/secret']},{roots:['/fixture','/newscope'],denied:[]}],
    history:{'/fixture':[100,1300],'/fixture/data':[100,300],'/fixture/secret':[0,1000],'/newscope':[0,900]}};
  const offline=context.offlineCustomPeriod(8*86400);
  assert.strictEqual(offline.delta['/fixture'],200,'offline growth excludes permission jumps from ancestors');
  assert.strictEqual(offline.delta['/fixture/data'],200);
  assert(!('/fixture/secret' in offline.delta));assert(!('/newscope' in offline.delta));
  assert.strictEqual(JSON.stringify(offline.culprits),JSON.stringify([['/fixture/data',300,200]]));
  context.D.snap_scopes=undefined;
  assert.strictEqual(context.offlineCustomPeriod(8*86400).ok,false,'older reports cannot invent permission comparisons');
  console.log('Shared presets, range validation, asynchronous reads and offline permission-aware comparisons passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
