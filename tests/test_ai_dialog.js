// Exercise the real analysis sheet, including the native delete handoff and modal keyboard loop.
const assert=require('assert'),fs=require('fs'),vm=require('vm'),path=require('path');
const source=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
class Element {
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.events={};this.style={};this._text='';this.hidden=false;this.tabIndex=['button','input','select','textarea'].includes(tag)?0:-1;}
  set textContent(value){this._text=String(value);this.children=[];}
  get textContent(){return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join('');}
  get childElementCount(){return this.children.filter(c=>c instanceof Element).length;}
  get isConnected(){return this===document.body||!!this.parent?.isConnected;}
  append(...kids){for(const child of kids){if(child instanceof Element)child.parent=this;this.children.push(child);}}
  replaceChildren(...kids){this.children=[];this._text='';this.append(...kids);}
  setAttribute(key,value){this.attrs[key]=value;if(key==='hidden')this.hidden=true;}
  addEventListener(key,fn){this.events[key]=fn;}
  querySelectorAll(selector){const tags=selector.split(',').map(s=>s.trim());return this.children.flatMap(c=>c instanceof Element?[...(tags.includes(c.tag)?[c]:[]),...c.querySelectorAll(selector)]:[]);}
  contains(element){return this===element||this.children.some(c=>c instanceof Element&&c.contains(element));}
  getClientRects(){return this.hidden?[]:[{}];}
  focus(){document.activeElement=this;}
  click(){return this.events.click?.({target:this,currentTarget:this});}
}
const document={body:new Element('body'),activeElement:null,createElement:tag=>new Element(tag),getElementById:id=>elements[id]},elements={};
for(const id of ['ai-drawer','ai-mask','ai-title','ai-path','ai-close','ai-body','ai-footer'])elements[id]=new Element(id==='ai-close'?'button':'div');
document.body.append(elements['ai-mask'],elements['ai-drawer']);elements['ai-drawer'].append(elements['ai-title'],elements['ai-path'],elements['ai-close'],elements['ai-body'],elements['ai-footer']);
elements['ai-drawer'].hidden=true;elements['ai-footer'].hidden=true;
const opener=new Element('button');document.body.append(opener);opener.focus();
const events={},calls=[],deletions=[];
let response={ok:true,result:{verdict:'safe',what:'测试缓存',detail:'用于测试的缓存说明',owner:'Fixture',impact:'可以重新生成',how:'在应用中清理',confidence:'high'},ts:123,endpoint:'默认 API',model:'fixture-model'};
const context={Node:Element,document,IN_APP:true,aiConfigured:true,KB:1024,aiCache:new Map(),aiJob:new Map(),state:{page:'perf'},PAGE_RENDER:{},
  VERDICT:{safe:{label:'可以删除',c:'green',bg:'white'},caution:{label:'谨慎删除',c:'orange',bg:'white'}},
  icon:()=>new Element('svg'),shortPath:p=>p,fmtB:v=>String(v),fmtTime:v=>String(v),deleteBlocked:()=>'',goneInfo:()=>false,
  requestDelete:(...args)=>deletions.push(args),reveal:()=>{},copyPath:()=>{},store:{set:()=>{}},showPage:()=>{},
  cli:async(args)=>{calls.push(args);return response;},addEventListener:(key,fn)=>events[key]=fn};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
  source.slice(source.indexOf('let aiToken ='),source.indexOf('window.mpDeleted =')),context);
const buttons=()=>elements['ai-footer'].querySelectorAll('button');
const button=text=>buttons().find(el=>el.textContent===text);
(async()=>{
  context.openAI('/tmp/cache',10);await Promise.resolve();
  assert(elements['ai-body'].textContent.includes('测试缓存'));assert.strictEqual(elements['ai-body'].querySelectorAll('button').length,0,'actions stay in the fixed footer');
  assert.deepStrictEqual(buttons().map(el=>el.textContent),['在 Finder 中显示','复制路径','删除…','重新分析','完成']);
  button('删除…').click();assert.deepStrictEqual(deletions,[['/tmp/cache',10240]],'delete keeps the existing native confirmation handoff');
  let prevented=false;button('完成').focus();events.keydown({key:'Tab',preventDefault:()=>prevented=true});
  assert(prevented);assert.strictEqual(document.activeElement,elements['ai-close'],'Tab from last control loops inside the sheet');
  prevented=false;events.keydown({key:'Tab',shiftKey:true,preventDefault:()=>prevented=true});
  assert(prevented);assert.strictEqual(document.activeElement,button('完成'),'Shift+Tab from first control loops to the last');
  opener.focus();events.keydown({key:'Tab',preventDefault:()=>{}});assert.strictEqual(document.activeElement,elements['ai-close'],'background focus is returned to the modal');
  button('重新分析').click();await Promise.resolve();assert(calls.at(-1).includes('--refresh'));
  events.keydown({key:'Escape',preventDefault:()=>{}});assert(elements['ai-drawer'].hidden);assert.strictEqual(document.activeElement,opener,'closing restores the opener');
  response={ok:false,error:'fixture failure'};context.openAI('/tmp/cache',10);await Promise.resolve();
  assert(elements['ai-body'].textContent.includes('fixture failure'));assert(button('重试'));assert(button('检查 API 设置'));
  console.log('AI sheet footer, native delete handoff, retry, focus loop and opener restoration passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
