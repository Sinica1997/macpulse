// Large-file cleanup must work without growth history or any selected period.
const assert=require('assert'),fs=require('fs'),path=require('path'),vm=require('vm');
const source=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
class Element {
  constructor(tag){this.tag=tag;this.children=[];this.attrs={};this.events={};this._text='';this.style={};}
  append(...children){this.children.push(...children);}
  replaceChildren(...children){this.children=children;this._text='';}
  set textContent(value){this._text=String(value);this.children=[];}
  get textContent(){return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join('');}
  setAttribute(key,value){this.attrs[key]=value;}
  addEventListener(key,value){this.events[key]=value;}
  querySelectorAll(tag){return this.children.flatMap(c=>c instanceof Element?[...(c.tag===tag?[c]:[]),...c.querySelectorAll(tag)]:[]);}
}
const host=new Element('div'),opened=[],actions=[],writes=[];
const nodes=new Map([
  ['/data/Big Model.gguf',{path:'/data/Big Model.gguf',kb:400000,file:true}],
  ['/data/Archive.zip',{path:'/data/Archive.zip',kb:200000,file:true}],
  ['/data/Small.txt',{path:'/data/Small.txt',kb:10,file:true}],
  ['/data/Folder',{path:'/data/Folder',kb:900000,file:false}]
]);
const context={Node:Element,document:{createElement:tag=>new Element(tag),getElementById:()=>host},nodes,KB:1024,
  state:{fSort:'delta',fDir:'asc',fTop:40},D:{config:{cleanup_min_mb:100}},pageAI:{files:[]},
  cleanupMinB:()=>100e6,baseName:p=>p.split('/').at(-1),goneInfo:()=>false,fmtB:b=>b+' B',
  fill:(box,...kids)=>box.replaceChildren(...kids),cardHead:(title,options)=>new Element('header'),
  topSelect:()=>new Element('select'),aiPageBtn:()=>new Element('button'),aiHead:()=>new Element('th'),
  aiCell:()=>new Element('td'),pathCell:p=>{const e=new Element('td');e.textContent=p;return e;},
  actionBtns:p=>{const e=new Element('button');e.events.click=()=>actions.push(p);return e;},
  rowCls:()=>'',goTo:p=>opened.push(p),store:{set:(...args)=>writes.push(args)}};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
  source.slice(source.indexOf('function sortRows('),source.indexOf('function growthItems('))+
  source.slice(source.indexOf('function largeFileType('),source.indexOf('/* ───────── 已删除但仍被占用的空间')),context);
context.renderFiles();
assert.strictEqual(context.state.fSort,'size','legacy growth sorting migrates to the largest files');
let rows=host.querySelectorAll('tr');
assert.strictEqual(rows.length,3);
assert(rows[0].textContent.includes('类型')&&rows[0].textContent.includes('大小'));
assert(!rows[0].textContent.includes('变化'),'large files do not depend on global growth controls');
assert(rows[1].textContent.includes('Big Model.gguf')&&rows[1].textContent.includes('模型文件'));
assert(rows[2].textContent.includes('Archive.zip')&&rows[2].textContent.includes('压缩包'));
assert(!host.textContent.includes('Small.txt')&&!host.textContent.includes('/data/Folder'));
rows[1].events.click();assert.deepStrictEqual(opened,['/data/Big Model.gguf']);
rows[1].querySelectorAll('button').at(-1).events.click();assert.deepStrictEqual(actions,['/data/Big Model.gguf']);
assert.strictEqual(context.pageAI.files.length,2,'per-file AI remains available');
const nameSort=rows[0].querySelectorAll('button')[0];nameSort.events.click();
rows=host.querySelectorAll('tr');assert(rows[1].textContent.includes('Archive.zip'));
context.state.fTop=1;context.renderFiles();assert.strictEqual(host.querySelectorAll('tr').length,2);
nodes.clear();context.renderFiles();assert(host.textContent.includes('没有符合条件的大文件'));
console.log('Independent large-file cleanup, file types, sorting, threshold, limits, AI and actions passed without growth history.');
