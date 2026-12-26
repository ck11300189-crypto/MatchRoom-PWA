#!/usr/bin/env node
// MatchRoom 健康檢查：發版前必跑 node tests/health-check.js
// 1) 前端 rpc 呼叫 vs SQL migration 函式定義（名稱+參數）
// 2) 線上 Supabase OpenAPI 實際存在的 RPC（名稱+參數）
// 3) 版號同步 4) 三份前端一致 5) 邏輯測試
const fs=require('fs'),path=require('path'),{execSync}=require('child_process');
const ROOT=path.join(__dirname,'..');
let fail=0,warn=0;
const bad=m=>{console.log('❌ '+m);fail++}, ok=m=>console.log('✅ '+m), wn=m=>{console.log('⚠️ '+m);warn++};

// --- 前端呼叫 ---
const feFiles=['app.js','central.js','features.js','templates.js','auth.js','i18n.js'];
const calls={};
for(const f of feFiles){const src=fs.readFileSync(path.join(ROOT,f),'utf8');
  const re=/rpc\(\s*(?:[^)]*?\?\s*)?['"]([a-z_]+)['"](?:\s*:\s*['"]([a-z_]+)['"])?\s*,\s*\{([^}]*)\}/gs;
  let m;while(m=re.exec(src)){for(const name of [m[1],m[2]].filter(Boolean)){
    const params=[...m[3].matchAll(/(p_[a-z_]+)\s*:/g)].map(x=>x[1]);
    calls[name]=new Set([...(calls[name]||[]),...params]);}}}

// --- SQL 定義 ---
const sqlDefs={};
for(const f of fs.readdirSync(path.join(ROOT,'supabase')).filter(x=>x.endsWith('.sql')).sort((a,b)=>(a==='schema.sql'?-1:b==='schema.sql'?1:a.localeCompare(b)))){
  const src=fs.readFileSync(path.join(ROOT,'supabase',f),'utf8');
  const re=/create\s+(?:or\s+replace\s+)?function\s+(?:public\.)?([a-z_]+)\s*\(([^)]*)\)/gis;let m;
  while(m=re.exec(src)){const params=m[2].split(',').map(s=>s.trim().split(/\s+/)[0]).filter(s=>s.startsWith('p_'));
    sqlDefs[m[1]]={params,file:f};}}

console.log('== RPC 前端 vs SQL ==');
for(const [name,params] of Object.entries(calls)){
  const d=sqlDefs[name];
  if(!d){bad(`${name}：前端有呼叫，SQL migration 無定義`);continue}
  const missing=[...params].filter(p=>!d.params.includes(p));
  if(missing.length)bad(`${name}：前端傳 ${missing.join(',')} 但 SQL 定義沒有（${d.file}）`);
  else ok(`${name} (${[...params].join(',')||'無參數'})`);
}

// --- 線上 OpenAPI ---
(async()=>{
  console.log('\n== 線上 Supabase RPC ==');
  try{
    const key='sb_publishable_YNewY1g0fki6-5Ha-N70aQ_1xLG9jg1';
    for(const [name,params] of Object.entries(calls)){
      const dummy={};for(const p of params)dummy[p]=
        /ms|stars|version|sort|since/.test(p)&&p!=='p_target_version'&&p!=='p_app_version'&&p!=='p_version'?0:
        /enabled|active|force/.test(p)?false:
        p==='p_state'||p==='p_payload'?null:
        p==='p_code'?'__healthcheck__':p==='p_content'||p==='p_password'?'':'__hc__';
      const r=await fetch('https://kmblmmwcdqckolgxksyv.supabase.co/rest/v1/rpc/'+name,
        {method:'POST',headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify(dummy)});
      const body=await r.json().catch(()=>({}));
      if(body.code==='PGRST202'||/Could not find the function/.test(body.message||''))
        bad(`${name}：線上不存在（migration 未執行？）`);
      else ok(`${name} 線上存在`);
    }
  }catch(e){wn('線上檢查失敗（網路？）：'+e.message)}

  // --- 版號同步 ---
  console.log('\n== 版號同步 ==');
  const ver=fs.readFileSync(path.join(ROOT,'VERSION.txt'),'utf8').trim();
  const checks=[
    ['version.json',JSON.parse(fs.readFileSync(path.join(ROOT,'version.json'),'utf8')).version],
    ['central.js',(fs.readFileSync(path.join(ROOT,'central.js'),'utf8').match(/APP_VERSION\s*=\s*['"]([\d.]+(?:-[\w]+)?)/)||[])[1]],
    ['features.js',(fs.readFileSync(path.join(ROOT,'features.js'),'utf8').match(/APP_VERSION\s*=\s*['"]([\d.]+(?:-[\w]+)?)/)||[])[1]],
    ['sw.js',(fs.readFileSync(path.join(ROOT,'sw.js'),'utf8').match(/CACHE_VERSION\s*=\s*['"][^'"]*?([\d]+\.[\d]+\.[\d]+(?:-[\w]+)?)/)||[])[1]],
    ['build.gradle',(fs.readFileSync(path.join(ROOT,'app/build.gradle'),'utf8').match(/versionName\s*['"]([\d.]+(?:-[\w]+)?)/)||[])[1]],
  ];
  for(const [f,v] of checks) v===ver?ok(`${f} ${v}`):bad(`${f} 版號 ${v} ≠ VERSION.txt ${ver}`);

  // --- 三份前端 ---
  console.log('\n== 三份前端一致 ==');
  for(const f of [...feFiles,'index.html','style.css','sw.js']){
    try{execSync(`cmp -s ${ROOT}/${f} ${ROOT}/web/${f} && cmp -s ${ROOT}/${f} ${ROOT}/app/src/main/assets/${f}`);ok(f)}
    catch{bad(`${f} 三份不一致`)}}

  // --- 邏輯測試 ---
  console.log('\n== 邏輯測試 ==');
  try{execSync('node tests/logic.test.js',{cwd:ROOT,stdio:'pipe'});ok('logic.test.js')}
  catch(e){bad('logic.test.js 失敗\n'+e.stdout)}

  console.log(`\n結果：${fail} 失敗、${warn} 警告`);
  process.exit(fail?1:0);
})();
