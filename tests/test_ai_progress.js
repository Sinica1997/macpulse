// Each production worker publishes its result while the other request is still pending.
const assert=require('assert'),fs=require('fs'),vm=require('vm'),path=require('path');
const source=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
const requests=[],frames=[],messages=[];
const context={D:{ai:{configured:true}},IN_APP:true,state:{page:'cleanup'},store:{set(){}},showPage(){},
  cli:args=>new Promise(resolve=>requests.push({args,resolve})),toast:text=>messages.push(text),
  PAGE_RENDER:{cleanup:()=>frames.push(vm.runInContext('({done:aiRun.done,total:aiRun.total,active:aiRun.active,cache:[...aiCache.keys()],jobs:Object.fromEntries(aiJob)})',context))}};
vm.createContext(context);
vm.runInContext(source.slice(source.indexOf('const aiCache ='),source.indexOf('let aiToken =')),context);
const inspect=()=>vm.runInContext('({done:aiRun.done,total:aiRun.total,active:aiRun.active,cache:Object.fromEntries(aiCache),jobs:Object.fromEntries(aiJob)})',context);
const tick=()=>new Promise(resolve=>setImmediate(resolve));
(async()=>{
  vm.runInContext("pageAI.cleanup=['/a','/b','/c','/d'].map(p=>({p,kb:1}));",context);
  const running=context.runPageAI('cleanup',false);
  assert.strictEqual(requests.length,2,'only the active workers issue requests');
  assert.deepStrictEqual(requests.map(r=>Array.from(r.args)),[['ai','explain','/a'],['ai','explain','/b']]);
  assert.strictEqual(inspect().jobs['/c'],'queued','waiting rows are distinguished from active requests');
  requests[1].resolve({ok:true,result:{verdict:'safe',what:'B'},ts:11});await tick();
  assert.strictEqual(inspect().done,1);
  assert.strictEqual(inspect().cache['/b'].what,'B','the faster result is visible before the slow request completes');
  assert.strictEqual(inspect().jobs['/a'],'run');
  assert(frames.some(frame=>frame.done===1&&frame.cache.includes('/b')),'progress redraws after every item');
  assert.strictEqual(requests[2].args[2],'/c','a free worker starts the next queued item');
  vm.runInContext('aiRun.stop=true',context);
  requests[2].resolve({ok:false,error:'Fixture failure'});await tick();
  assert.strictEqual(inspect().done,2,'errors count as completed items and remain visible');
  assert.strictEqual(inspect().jobs['/c'],'Fixture failure');
  assert.strictEqual(requests.length,3,'stop prevents further queued requests');
  requests[0].resolve({ok:true,result:{verdict:'keep',what:'A'},ts:12});await running;
  assert.strictEqual(inspect().done,3);
  assert.strictEqual(inspect().active,false);
  assert.strictEqual(inspect().jobs['/d'],undefined,'unstarted rows return to their normal state after stopping');
  assert(messages.at(-1).includes('3/4'));
  vm.runInContext("pageAI.cleanup=[{p:'/b',kb:1}]",context);
  const refreshing=context.runPageAI('cleanup',true);
  assert.deepStrictEqual(Array.from(requests[3].args),['ai','explain','/b','--refresh']);
  requests[3].resolve({ok:true,result:{verdict:'caution',what:'Refreshed'},ts:13});await refreshing;
  assert.strictEqual(inspect().cache['/b'].what,'Refreshed');
  assert.strictEqual(inspect().done,1);
  console.log('AI incremental results, item-level progress, bounded concurrency, failure isolation, stop and refresh passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
