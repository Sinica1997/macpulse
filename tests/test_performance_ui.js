// Exercise persisted/live chart boundaries and peak reconstruction without a native session.
const assert=require('assert'),fs=require('fs'),vm=require('vm'),path=require('path');
const template=fs.readFileSync(path.join(__dirname,'..','report_template.html'),'utf8');
const now=1800000000;
const context={Date:{now:()=>now*1000},perf:{hist:[{t:now-30,cpu:{total:30}},{t:now-10,cpu:{total:40}}]},
  performanceArchive:{range:3600,rows:[{t:now-4000},{t:now-100,cpu:{total:20},first_t:now-110,gap:true},
    {t:now-20,cpu:{total:25}},{t:now+1}]}};
vm.createContext(context);
vm.runInContext(template.slice(template.indexOf('function performanceChartRows('),template.indexOf('function liveChart(')),context);
const rows=context.performanceChartRows();
assert.deepStrictEqual(Array.from(rows,row=>row.t),[now-100,now-20,now-10]);
assert.strictEqual(rows[0].gap,true,'persisted gaps must survive the live merge');
context.performanceArchive.range=60;
assert.deepStrictEqual(Array.from(context.performanceChartRows(),row=>row.t),[now-20,now-10]);
context.performanceArchive.range=7*86400;
context.performanceArchive.rows=[{t:now-900,first_t:now-1800},{t:now-5,first_t:now-899}];
assert.deepStrictEqual(Array.from(context.performanceChartRows(),row=>row.t),[now-900,now-5],
  'long aggregate buckets must not disappear where recent live samples overlap their interval');
const row={t:now,cpu:{total:10},gpu:[{util:20}],mem:{used:100,total:1000},peaks:{'cpu.total':95,'gpu.0.util':80,'mem.used':400,'missing.value':99}};
const peak=context.performancePeakSample(row);
assert.strictEqual(peak.cpu.total,95);assert.strictEqual(peak.gpu[0].util,80);assert.strictEqual(peak.mem.used,400);
assert.strictEqual(row.cpu.total,10,'drawing peaks must never mutate averages');
assert.strictEqual(peak.missing,undefined,'peaks cannot invent absent hardware');
assert.strictEqual(context.performancePeakSample(row),peak,'peak conversion is cached across metric charts');
console.log('Performance range boundaries, persisted/live merge, gaps, peak reconstruction and caching passed.');
context.D={config:{performance_history_days:7,performance_history_max_gb:1}};
const saved=[];context.store={set:(key,value)=>saved.push([key,value])};
vm.runInContext(template.slice(template.indexOf('function performanceRetentionSeconds('),template.indexOf('function drawPerformanceCharts(')),context);
context.performanceArchive.range=7*86400;context.performanceArchive.loaded=123;
context.syncPerformanceRetention();
assert.strictEqual(context.performanceArchive.range,7*86400);
context.D.config.performance_history_days=1;context.performanceArchive.loaded=123;
assert.strictEqual(context.syncPerformanceRetention(),true);
assert.strictEqual(context.performanceArchive.range,86400,'a lower retention limit clamps both chart range and next selector value');
assert.strictEqual(context.performanceArchive.loaded,0,'retention changes must bypass the minute-long query cache');
assert.deepStrictEqual(saved.at(-1),['mp-performance-range',86400]);
context.performanceArchive.loaded=123;context.D.config.performance_history_max_gb=.01;
assert.strictEqual(context.syncPerformanceRetention(),true);
assert.strictEqual(context.performanceArchive.loaded,0,'capacity changes must trigger immediate log maintenance on the next query');
assert.strictEqual(context.syncPerformanceRetention(),false,'stable settings must not continually invalidate the cache');
console.log('Performance retention clamp, selector state and capacity query invalidation passed.');
