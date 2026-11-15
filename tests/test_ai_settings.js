// Exercise the real API editor without requests to a paid model or the keychain.
const assert = require('assert'), fs = require('fs'), vm = require('vm'), path = require('path');
const source = fs.readFileSync(path.join(__dirname, '..', 'report_template.html'), 'utf8');
class Element {
  constructor(tag) { this.tag=tag; this.children=[]; this.attrs={}; this.events={}; this.style={}; this._text=''; this.hidden=false; }
  set textContent(v) { this._text=String(v); this.children=[]; }
  get textContent() { return this._text+this.children.map(c=>c instanceof Element?c.textContent:c).join(''); }
  get childElementCount() { return this.children.filter(c=>c instanceof Element).length; }
  get isConnected() { return this===document.body || !!this.parent?.isConnected; }
  append(...kids) { for(const kid of kids){ if(kid instanceof Element){kid.remove();kid.parent=this;} this.children.push(kid); } }
  replaceChildren(...kids) { for(const kid of this.children)if(kid instanceof Element)kid.parent=null; this.children=[]; this._text=''; this.append(...kids); }
  remove() { if(this.parent){this.parent.children=this.parent.children.filter(c=>c!==this);this.parent=null;} }
  setAttribute(k,v) { this.attrs[k]=v; if(k==='hidden')this.hidden=true; if(k==='class')this.className=v; }
  addEventListener(k,fn) { this.events[k]=fn; }
  querySelectorAll(selector) { const tags=selector.split(',').map(s=>s.trim()); return this.children.flatMap(c=>c instanceof Element?[...(tags.includes(c.tag)?[c]:[]),...c.querySelectorAll(selector)]:[]); }
  click() { return this.events.click?.({target:this,currentTarget:this}); }
  focus() { document.activeElement=this; }
  showModal() { this.open=true; }
  close() { this.open=false; this.events.close?.(); }
}
const document={body:new Element('body'),createElement:tag=>new Element(tag),activeElement:null,
  getElementById(id){return [this.body,...this.body.querySelectorAll('div, span, dialog, input')].find(el=>el.attrs.id===id);}};
const copy=value=>JSON.parse(JSON.stringify(value));
let stored={ok:true,strategy:'round_robin',endpoints:[{id:'fixture',name:'我的 API',model:'custom-model',base_url:'https://example.test/v1',wire_api:'responses',has_key:true,enabled:true}],
  builtin:{id:'macpulse-openai',name:'默认 API',model:'default-model',base_url:'https://default.test/v1',wire_api:'responses'}};
let modelResult={ok:true,models:['gpt-6-luna','gpt-6.1-sol','custom-model']}, failSave=false;
const calls=[], prompts=[];
const context={Node:Element,document,URL,IN_APP:true,aiConfigured:true,renderAIUsage:()=>{},renderPromptSettings:(host,config)=>prompts.push(config),
  cli:async(args,input)=>{
    calls.push({args,input:input?copy(input):undefined});
    if(args[1]==='get-config')return copy(stored);
    if(args[1]==='models')return copy(modelResult);
    if(args[1]==='save-config'){
      if(failSave)return {ok:false,error:'fixture failure'};
      stored={...stored,...copy(input),ok:true};
      stored.endpoints=stored.endpoints.map((ep,i)=>{const row={...ep,id:ep.id||'new-'+i,has_key:ep.has_key||!!ep.api_key};delete row.api_key;return row;});
      return copy(stored);
    }
    throw Error('unexpected request '+args.join(' '));
  }};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('function h('),source.indexOf('const NS ='))+
  source.slice(source.indexOf('function pfSection('),source.indexOf('function renderSettings('))+
  source.slice(source.indexOf('let aiForm ='),source.indexOf('function renderAIUsage('))+
  'function fill(el,...kids){el.replaceChildren(...kids.flat().filter(v=>v!=null&&v!==false));}',context);
const findButton=(host,text)=>host.querySelectorAll('button').find(b=>b.textContent===text);
const field=(host,name)=>host.querySelectorAll('input').find(i=>i.attrs['aria-label']===name);
const edit=(input,value)=>{input.value=value;input.events.input();};
(async()=>{
  const host=new Element('div');document.body.append(host);context.renderAISettings(host);await Promise.resolve();
  assert(host.textContent.includes('API 管理'));assert.strictEqual(prompts.length,1,'privacy/prompts load immediately');
  assert.strictEqual(host.querySelectorAll('input').filter(i=>i.attrs.type!=='checkbox').length,0,'API list contains summaries, not expanded forms');
  const before=copy(stored), editor=findButton(host,'编辑…').click();
  edit(field(editor,'名称'),'未存储的名称');edit(field(editor,'API Base URL'),'https://another-vendor.test/v1');
  assert.strictEqual(vm.runInContext('aiForm.endpoints[0].name',context),'我的 API','draft edits cannot mutate saved form');
  findButton(editor,'取消').click();assert.deepStrictEqual(stored,before);assert(!editor.isConnected);
  const draft=copy(stored.endpoints[0]), fields=context.apiEditorFields(draft);
  const getModels=findButton(fields,'获取模型列表'), choose=fields.querySelectorAll('select').find(s=>s.attrs['aria-label']==='选择可用模型');
  assert(choose.hidden);await getModels.click();assert(!choose.hidden);assert.strictEqual(choose.children.length,4);
  assert.strictEqual(draft.model,'custom-model','discovery never changes the model silently');
  choose.value='gpt-6-luna';choose.events.change();assert.strictEqual(draft.model,'gpt-6-luna');
  const modelInput=field(fields,'模型');assert.strictEqual(modelInput.value,'gpt-6-luna');
  edit(modelInput,'manual-model');modelResult={ok:false,error:'连接失败'};await getModels.click();
  assert.strictEqual(draft.model,'manual-model');assert(!getModels.disabled);
  const savedEditor=findButton(host,'编辑…').click();
  edit(field(savedEditor,'名称'),'其他服务');edit(field(savedEditor,'API Base URL'),'https://other-vendor.test/api/v1');
  await findButton(savedEditor,'存储').click();assert(!savedEditor.isConnected);
  assert.strictEqual(stored.endpoints[0].base_url,'https://other-vendor.test/api/v1');assert.strictEqual(stored.endpoints[0].name,'其他服务');
  assert(stored.endpoints[0].has_key,'blank key preserves stored credential');
  const saveCall=calls.filter(c=>c.args[1]==='save-config').at(-1);assert.strictEqual(saveCall.input.endpoints[0].api_key,'');
  context.renderAISettings(host);await Promise.resolve();assert(host.textContent.includes('其他服务'),'reopening reads the persisted configuration');
  failSave=true;const failedEditor=findButton(host,'编辑…').click();edit(field(failedEditor,'名称'),'失败的修改');
  await findButton(failedEditor,'存储').click();assert(failedEditor.isConnected);assert(failedEditor.textContent.includes('fixture failure'));
  assert.strictEqual(field(failedEditor,'名称').value,'失败的修改','failed save retains the editable draft');
  assert.strictEqual(field(failedEditor,'API Key').value,'','failed save never replaces an existing key');
  assert.strictEqual(vm.runInContext('aiForm.endpoints[0].name',context),'其他服务');findButton(failedEditor,'取消').click();failSave=false;
  const added=findButton(host,'添加 API…').click();findButton(added,'使用默认 API').click();
  assert.strictEqual(stored.endpoints.length,1,'adding stays a draft until saved');
  await findButton(added,'存储').click();assert.strictEqual(stored.endpoints.length,2);assert.strictEqual(stored.endpoints[1].name,'默认 API');
  const removeEditor=host.querySelectorAll('button').filter(b=>b.textContent==='编辑…')[1].click();
  await findButton(removeEditor,'移除 API').click();assert.strictEqual(stored.endpoints.length,1);assert.strictEqual(stored.endpoints[0].name,'其他服务');
  console.log('API summaries, isolated drafts, cancel, persistence, credential preservation, model discovery and removal passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
