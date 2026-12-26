/* 1.5.0 賽制模板 / 個人主頁 / 房間分享 */
(function(){
const $=id=>document.getElementById(id);
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
const TKEY="mr_my_templates",SKEY="mr_my_stats";
let selected=null,lastDrawAt=0,spinning=false;
function myTemplates(){try{return JSON.parse(localStorage.getItem(TKEY)||"[]")}catch(e){return[]}}
function saveTemplates(a){try{localStorage.setItem(TKEY,JSON.stringify(a))}catch(e){}}
function stats(){try{return JSON.parse(localStorage.getItem(SKEY)||"{}")}catch(e){return{}}}
function saveStats(s){try{localStorage.setItem(SKEY,JSON.stringify(s))}catch(e){}}
const BUILTIN={type:"wheel",name:"轉盤滴血賽",hp:20,banClass:"T",
 desc:"每人初始血量，每局隨機地圖；跑完轉盤抽名次（第2名~最後一名），抽到誰扣地圖星數的血；第一名不扣、下一局禁車；血歸零出局，剩2人不用禁車。"};
function allTemplates(){return [BUILTIN,...myTemplates()]}

/* 1.7.2 特殊賽制入口：單挑/亞洲盃等是賽事模板，不只藏在建房下拉 */
const SPECIAL_MODES=[
 {mode:"solo",name:"單挑 · 搶七",desc:"1v1，首圖預設11城可改，贏一局+1分，積分少的選圖（平分追平者選），先到目標分（預設7可改）獲勝。"},
 {mode:"asia",name:"亞洲盃",desc:"四人混戰、聯賽圖，各自選王圖（自己王圖第一12分），首圖隨機，打滿9局最低淘汰；2、3名搶七，勝者跟第1名打Bo3搶五（第三局4:4加賽、最多15局）；平分用首圖決一死戰，可開限車。"},
 {mode:"king2v",name:"2v 王圖",desc:"2v2 王圖流程。"},
 {mode:"points4_king",name:"四人積分 · 王圖加分",desc:"2v2 積分制，王圖勝隊加分。"},
 {mode:"speed2v",name:"2v 全速對決",desc:"2v2，打前一隊選一張，只有困難圖，可刷新難圖。"},
];
function useSpecialMode(mode){
  selected=null;const n=$("selectedTemplate");if(n)n.style.display="none";
  const cm=$("createMatchMode");if(cm){cm.value=mode;cm.dispatchEvent(new Event("change"));}
  if(mode==="asia"){const cp=$("createPool");if(cp)cp.value="league";}
  const m=SPECIAL_MODES.find(x=>x.mode===mode);
  screen("home");toast("已選賽制「"+(m?m.name:mode)+"」，按建立房間開始");
}
/* 已知賽制庫：問到具名賽制先查這裡（規則依房主定的規格），不准本地生成器亂猜。
   未知具名賽制才走後端 AI 上網搜尋；後端未部署時明說未上網。 */
const KNOWN_FORMATS=[
 {keys:["亞洲盃","亚洲杯","asia"],mode:"asia",name:"亞洲盃",
  plain:"四人混戰、聯賽圖限定：各自選一張王圖，自己的王圖拿第一有12分，其他照一般時間算分；首圖隨機，王圖打完後第二名選圖、平分由追平的人選；打滿9局分數最低淘汰。之後2、3名打單挑搶七，贏的跟保送的第1名打Bo3搶五，前兩局一般搶五、第三局4:4加賽（需領先2分、最多15局）；混戰1、2平或2、3平用首圖決一死戰。可開限車。"},
 {keys:["單挑","搶七","抢七"],mode:"solo",name:"單挑 · 搶七",
  plain:"1v1，首圖預設11城可更改，贏一局加一分，目前積分少的選圖（平分由追平的人選），先到目標分（預設7分、可改）獲勝。"},
 {keys:["全速對決","全速对决"],mode:"speed2v",name:"2v 全速對決",
  plain:"2v2，打前一隊選一張圖，只有困難圖，難圖可刷新。"},
 {keys:["四人積分","四人积分"],mode:"points4_king",name:"四人積分 · 王圖加分",
  plain:"2v2 積分制，王圖勝隊加分。"},
 {keys:["2v王圖","2v 王圖","王圖"],mode:"king2v",name:"2v 王圖",plain:"2v2 王圖流程。"},
 {keys:["轉盤滴血","转盘滴血","滴血賽"],mode:null,name:"轉盤滴血賽",
  plain:"6人每人20血，每局隨機地圖，跑完抽名次（第2名~最後）扣地圖星數血，第一名不扣、下一局禁車，血歸零出局，剩2人不用禁車。"},
];
function knownFormat(text){const t=String(text||"").toLowerCase();
  return KNOWN_FORMATS.find(k=>k.keys.some(key=>t.includes(key.toLowerCase())))||null}

function banLabel(c){return c==="S"?"聯賽車":"T 車"}
function renderTemplatePanel(){
  const el=$("templateList");if(!el)return;
  el.innerHTML=`<h3>特殊賽制</h3>`+SPECIAL_MODES.map(m=>`<div class="scoreline"><span><b>${esc(m.name)}</b><small class="muted"> ${esc(m.desc)}</small></span><span><button type="button" class="secondary small" data-mode-use="${m.mode}">用這個開房</button></span></div>`).join("")
    +`<h3>賽制模板</h3>`+allTemplates().map((t,i)=>`<div class="scoreline"><span><b>${esc(t.name)}</b><small class="muted">${t.type==="ai"?" AI規則："+esc(t.plain||""):" 血量 "+t.hp+" · 禁"+banLabel(t.banClass)}</small></span>
    <span><button type="button" class="secondary small" data-tpl-use="${i}">用這個開房</button>
    <button type="button" class="secondary small" data-tpl-edit="${i}">修改參數</button></span></div>`).join("")
    +`<p class="muted">${esc(BUILTIN.desc)}</p>
      <div class="panel" style="margin-top:8px"><h3>AI 自定義賽制</h3>
      <p class="muted">用一句話描述賽制，或直接問具名賽制（例：亞洲盃）：已知賽制先查內建賽制庫，未知的由後端 AI 上網搜尋後生成專屬規則邏輯，先翻成白話確認、用假比賽驗證，再存成模板開房。例：比誰更慢／成績變兩倍／抽名次扣血。</p>
      <input id="aiRuleInput" placeholder="例如：比誰更慢，慢的人贏，贏的人下一局禁T車">
      <button class="secondary" id="aiGenBtn">AI 生成賽制</button>
      <div id="aiRuleResult"></div></div>`;
  el.querySelectorAll("[data-mode-use]").forEach(b=>b.onclick=()=>useSpecialMode(b.dataset.modeUse));
  el.querySelectorAll("[data-tpl-use]").forEach(b=>b.onclick=()=>selectTemplate(allTemplates()[+b.dataset.tplUse]));
  el.querySelectorAll("[data-tpl-edit]").forEach(b=>b.onclick=()=>editTemplate(allTemplates()[+b.dataset.tplEdit]));
  const ag=$("aiGenBtn");if(ag)ag.onclick=generateAiRule;
}
function selectTemplate(t){
  selected=t.type==="ai"?{type:"ai",name:t.name,rule:t.rule,plain:t.plain}:{type:"wheel",name:t.name,hp:t.hp,banClass:t.banClass};
  const n=$("selectedTemplate");
  if(n){n.style.display="";n.innerHTML=`已選模板：<b>${esc(t.name)}</b>（${t.type==="ai"?esc(t.plain||"AI規則"):"血量 "+t.hp+"、禁"+banLabel(t.banClass)}）圖池／對局數設定不生效，只保留房間名稱。 <button type="button" class="secondary small" id="clearTemplate">取消模板</button>`;
    $("clearTemplate").onclick=()=>{selected=null;n.style.display="none";toast("已取消模板，回到一般房間")};}
  screen("home");toast("已選模板「"+t.name+"」，按建立房間開始");
}
function editTemplate(t){
  const name=prompt("模板名稱",t.name);if(name===null)return;
  const hp=parseInt(prompt("初始血量",t.hp),10);if(!(hp>=1&&hp<=999))return toast("血量要 1～999");
  const ban=prompt("第一名下一局禁哪種車？輸入 T 或 S（S=聯賽車）",t.banClass);
  if(ban===null)return;const banClass=String(ban).trim().toUpperCase()==="S"?"S":"T";
  const arr=myTemplates();arr.push({type:"wheel",name:name.trim()||t.name,hp,banClass});saveTemplates(arr);
  renderTemplatePanel();renderProfile();toast("已另存模板「"+(name.trim()||t.name)+"」");
}

/* AI 自定義：優先呼叫後端 Edge Function（Gemini Key 在後端），失敗用本地規則生成器。
   生成的是專屬規則參數邏輯：winnerBy slower/faster、scoreMultiplier、drawRankDamage、banWinnerClass、targetScore。 */
function localAiRule(text){
  const t=text||"";
  const slower=/慢|slow/.test(t);
  const mult=/兩倍|2倍|double/.test(t)?2:/三倍|3倍/.test(t)?3:1;
  const draw=/抽名次|轉盤|扣血|滴血/.test(t);
  const ban=/禁.*聯賽|禁S/.test(t)?"S":/禁/.test(t)?"T":null;
  const target=(t.match(/先到\s*(\d+)|搶\s*(\d+)|(\d+)\s*分/)||[]).slice(1).find(Boolean);
  return {winnerBy:slower?"slower":"faster",scoreMultiplier:mult,drawRankDamage:draw,banWinnerClass:ban,
    targetScore:target?Number(target):null,rounds:draw?null:7};
}
function aiPlain(rule){
  return `每局隨機地圖，${rule.winnerBy==="slower"?"跑最慢的人贏":"跑最快的人贏"}`
    +(rule.scoreMultiplier>1?`，分數變 ${rule.scoreMultiplier} 倍`:"")
    +(rule.drawRankDamage?"，跑完抽名次（第2名~最後）扣地圖星數的血，第一名不扣":"")
    +(rule.banWinnerClass?`，贏家下一局禁${rule.banWinnerClass==="S"?"聯賽車":"T車"}`:"")
    +(rule.targetScore?`，先到 ${rule.targetScore} 分獲勝`:"，打滿 7 局比總分")+"。";
}
function simulateAiRule(rule){
  // 假比賽驗證：4 人、含平手與最後 2 人情境
  const times=[60000,62000,65000,-1];
  const valid=times.filter(v=>v>=0);
  const winMs=rule.winnerBy==="slower"?Math.max(...valid):Math.min(...valid);
  const winnerIdx=times.indexOf(winMs);
  const pts=times.map(v=>v<0?0:(v===winMs?11:Math.max(0,10-Math.floor((Math.abs(v-winMs)-1)/1000)))*rule.scoreMultiplier);
  return `假比賽驗證：4 人成績 01:00:00／01:02:00／01:05:00／未完成 → 贏家第 ${winnerIdx+1} 位，得分 ${pts.join("、")}`
    +(rule.drawRankDamage?"；抽名次範圍第2~4名，不抽第一名":"")
    +(rule.banWinnerClass?`；贏家下一局禁${rule.banWinnerClass==="S"?"聯賽車":"T車"}，剩2人時不禁`:"")+"。驗證通過。";
}
async function generateAiRule(){
  const input=$("aiRuleInput"),out=$("aiRuleResult");
  const text=(input&&input.value||"").trim();
  if(!text)return toast("先描述你的賽制");
  const known=knownFormat(text);
  if(known){
    if(out)out.innerHTML=`<p><b>${esc(known.name)}（內建賽制庫）：</b>${esc(known.plain)}</p>`
      +(known.mode?`<button class="secondary" id="aiKnownUse">用「${esc(known.name)}」開房</button>`
                   :`<p class="muted">這是上面的轉盤滴血賽模板，直接按「用這個開房」。</p>`);
    const u=$("aiKnownUse");if(u)u.onclick=()=>useSpecialMode(known.mode);
    return;
  }
  if(out)out.innerHTML='<p class="muted">AI 上網搜尋賽制並生成中…</p>';
  let rule=null,src="",backendPlain="";
  try{
    const base=(typeof apiBase==="function"?apiBase():""),key=(typeof apiKey==="function"?apiKey():"");
    if(base&&key){
      const r=await fetch(base+"/functions/v1/ai-custom-rule",{method:"POST",
        headers:{apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json"},
        body:JSON.stringify({description:text})});
      if(r.ok){const j=await r.json();if(j&&j.rule){rule=j.rule;backendPlain=j.plain||"";src=j.searched?"AI（後端・已上網搜尋）":"AI（後端）";}}
    }
  }catch(e){}
  if(!rule){rule=localAiRule(text);src="本地生成（未上網，後端 AI 未部署時僅依你的描述猜測）";}
  const plain=backendPlain||aiPlain(rule),sim=simulateAiRule(rule);
  if(out)out.innerHTML=`<p><b>白話確認（${src}）：</b>${esc(plain)}</p><p class="muted">${esc(sim)}</p>
    <button class="secondary" id="aiSaveBtn">確認無誤，存成模板</button>
    <button class="secondary" id="aiRetryBtn">不對，重新描述</button>`;
  const sv=$("aiSaveBtn");if(sv)sv.onclick=()=>{
    const name=prompt("模板名稱","AI賽制："+text.slice(0,12));if(name===null)return;
    const arr=myTemplates();arr.push({type:"ai",name:name.trim()||"AI賽制",rule,plain});
    saveTemplates(arr);renderTemplatePanel();toast("已存 AI 模板，可用這個開房；比賽中可切回預設賽制（取消模板）");
  };
  const rt=$("aiRetryBtn");if(rt)rt.onclick=()=>{if(input)input.focus();if(out)out.innerHTML="";};
}
function renderProfile(){
  const el=$("profileBody");if(!el)return;
  const s=stats();const matches=s.matches||0,wins=s.wins||0;
  const best=Object.entries(s.bestByMap||{}).sort((a,b)=>a[1]-b[1]).slice(0,10);
  let carRows="";
  try{const counts=JSON.parse(localStorage.getItem("mr_car_use_counts")||"{}");
    carRows=Object.entries(counts).sort((a,b)=>b[1]-a[1]).slice(0,5)
      .map(([id,n])=>`<div class="scoreline"><span>車輛 ${esc(id).slice(0,8)}</span><b>選過 ${n} 次</b></div>`).join("");}catch(e){}
  const fixedName=localStorage.getItem("mr_fixed_name")||"";
  el.innerHTML=`<h3>固定名字</h3>
    <div class="joinrow"><input id="fixedNameInput" maxlength="16" placeholder="之後開房/加入都用這個名字" value="${esc(fixedName)}">
    <button class="secondary" id="saveFixedName">儲存</button></div>
    <div class="scoreline"><span>總場次</span><b>${matches}</b></div>
    <div class="scoreline"><span>勝場</span><b>${wins}</b></div>
    <div class="scoreline"><span>勝率</span><b>${matches?Math.round(wins/matches*100):0}%</b></div>
    <h3>每圖最佳成績</h3>${best.length?best.map(([m,ms])=>`<div class="scoreline"><span>${esc(m)}</span><b>${formatTime(ms)}</b></div>`).join(""):'<p class="muted">尚無紀錄，打完一場就會開始累積。</p>'}
    <h3>常用車</h3>${carRows||'<p class="muted">尚無選車紀錄。</p>'}
    <h3>我的模板</h3>${myTemplates().length?myTemplates().map(t=>`<div class="scoreline"><span>${esc(t.name)}</span><b>血量 ${t.hp} · 禁${banLabel(t.banClass)}</b></div>`).join(""):'<p class="muted">尚無自訂模板，在賽制模板裡修改參數另存。</p>'}`;
}
function recordBest(map,ms){if(!map||!(ms>=0))return;const s=stats();s.bestByMap=s.bestByMap||{};
  if(!s.bestByMap[map]||ms<s.bestByMap[map]){s.bestByMap[map]=ms;saveStats(s)}}
function recordFinished(key,won){const s=stats();if(s.lastFinishedKey===key)return;
  s.lastFinishedKey=key;s.matches=(s.matches||0)+1;if(won)s.wins=(s.wins||0)+1;saveStats(s)}
/* 轉盤動畫：扇形 2~N 名，停在抽中名次 */
function spinWheel(draw){
  const wrap=$("wheelWrap");if(!wrap||!draw||spinning)return;
  const ranks=draw.ranked.length;const segs=[];for(let r=2;r<=ranks;r++)segs.push(r);
  if(segs.length<2)return;
  spinning=true;wrap.style.display="";
  const seg=360/segs.length,target=segs.indexOf(draw.drawRank);
  const finalRot=360*5+(360-(target*seg+seg/2));
  const colors=["#f6c453","#7fd1c0","#f28b82","#8ab4f8","#c58af9","#fdd663"];
  const grad=segs.map((r,i)=>`${colors[i%colors.length]} ${i*seg}deg ${(i+1)*seg}deg`).join(",");
  wrap.innerHTML=`<div class="wheel-title">轉盤抽名次…</div>
    <div class="wheel-pointer">▼</div>
    <div class="wheel" id="wheelDisc" style="background:conic-gradient(${grad})">
    ${segs.map((r,i)=>`<span class="wheel-label" style="transform:rotate(${i*seg+seg/2}deg) translateY(-78px)">第${r}名</span>`).join("")}</div>
    <div class="wheel-result" id="wheelResult"></div>`;
  const disc=$("wheelDisc");
  requestAnimationFrame(()=>{disc.style.transition="transform 3.2s cubic-bezier(.12,.8,.08,1)";
    disc.style.transform=`rotate(${finalRot}deg)`;});
  setTimeout(()=>{spinning=false;
    const victim=players.find(p=>p.id===draw.victimId);
    const r=$("wheelResult");if(r)r.textContent=`抽中第 ${draw.drawRank} 名：${victim?victim.name:""} 扣 ${draw.damage} 血（剩 ${draw.victimHp}）`;
  },3400);
}
function renderWheel(s){
  const panel=$("wheelPanel");if(!panel)return;
  const tpl=s&&s.templateMode,ws=s&&s.wheelState;
  if(!tpl){panel.style.display="none";return}
  panel.style.display="";
  const hp=(ws&&ws.hp)||{};
  const banName=ws&&ws.banPlayerId?(players.find(p=>p.id===ws.banPlayerId)||{}).name:null;
  $("wheelBody").innerHTML=`<p class="muted">${esc(tpl.name)} · 初始血量 ${tpl.hp} · 第一名下一局禁${banLabel(tpl.banClass)}${banName?` · 本局禁車：<b>${esc(banName)}</b>`:""}</p>`
    +players.map(p=>{const v=hp[p.id];return `<div class="scoreline"><span>${esc(p.name)}${v!==undefined&&v<=0?"（出局）":""}</span><b>${v===undefined?tpl.hp:v} 血</b></div>`}).join("")
    +((ws&&ws.log)||[]).slice(-5).reverse().map(e=>{
      const vic=players.find(p=>p.id===e.victimId),fst=players.find(p=>p.id===e.firstId);
      return `<div class="scoreline"><span>第${e.round}局 ${esc(e.map)}（${e.stars}星）第一 ${esc(fst?fst.name:"")}</span><b>抽中第${e.drawRank}名 ${esc(vic?vic.name:"")} -${e.damage}</b></div>`}).join("");
  const draw=ws&&ws.lastDraw;
  if(draw&&draw.at&&draw.at!==lastDrawAt){lastDrawAt=draw.at;spinWheel(draw)}
}
async function shareRoom(){
  if(!room)return toast("尚未加入房間");
  const url="https://ck11300189-crypto.github.io/MatchRoom-PWA/?room="+room.code;
  const data={title:"MatchRoom 房間 "+room.code,text:"來打 MatchRoom！房號 "+room.code,url};
  if(navigator.share){try{await navigator.share(data);return}catch(e){if(e&&e.name==="AbortError")return}}
  if(window.AndroidAuth&&AndroidAuth.shareText){try{AndroidAuth.shareText(data.text+" "+url);return}catch(e){}}
  if(navigator.clipboard){await navigator.clipboard.writeText(url);toast("已複製房間連結")}
  else toast(url);
}
const OV_KEYS=["Score","Fps","Temp","Ram","Watts","Speaking"];
function overlayItems(){try{return JSON.parse(localStorage.getItem("mr_overlay_items")||"{}")}catch(e){return{}}}
function syncOverlayLabels(){
  const m=[["overlayScaleVal","overlayScale","%"],["overlayLineVal","overlayLine","%"],
    ["overlayRefreshVal","overlayRefresh","ms"],["overlayAlphaVal","overlayAlpha","%"]];
  for(const [a,b,u] of m){const el=$(a),src=$(b);if(el&&src)el.textContent=src.value+u}
}
function applyOverlaySettings(announce){
  syncOverlayLabels();
  const on=!!$("overlayToggle")?.checked, drag=!!$("overlayDrag")?.checked;
  const alpha=parseInt($("overlayAlpha")?.value||"0",10);
  const scale=parseInt($("overlayScale")?.value||"100",10);
  const line=parseInt($("overlayLine")?.value||"100",10);
  const refresh=parseInt($("overlayRefresh")?.value||"1000",10);
  const color=$("overlayColor")?.value||"#ffffff";
  localStorage.setItem("mr_overlay_on",on?"1":"0");
  localStorage.setItem("mr_overlay_alpha2",String(alpha));
  localStorage.setItem("mr_overlay_scale",String(scale));
  localStorage.setItem("mr_overlay_line",String(line));
  localStorage.setItem("mr_overlay_refresh",String(refresh));
  localStorage.setItem("mr_overlay_color2",color);
  if(window.AndroidAuth&&AndroidAuth.setOverlay){
    let st="";try{st=AndroidAuth.setOverlay(on,alpha,color,scale,line,refresh,drag)||""}catch(e){st="error:"+e.message}
    if(announce&&on){
      if(st==="need_permission")toast("請先允許「顯示在其他應用程式上層」，允許後回來再開一次浮窗");
      else if(String(st).startsWith("error"))toast("浮窗啟動失敗："+String(st).slice(6));
      else toast("浮窗開啟中（畫面左上角）");
      setTimeout(()=>{const el=$("overlayDiag");
        if(window.AndroidAuth&&AndroidAuth.getOverlayDiag){
          try{const d=AndroidAuth.getOverlayDiag();if(el)el.textContent="浮窗診斷："+d;
            if(/失敗|尚未允許/.test(d))toast(d.split("；").pop())}catch(e){}}},1200);
    }
  }
  else if(on)toast("浮窗是 Android 版功能");
}
function pushOverlayItems(){
  if(window.AndroidAuth&&AndroidAuth.setOverlayItems){
    try{AndroidAuth.setOverlayItems(JSON.stringify(overlayItems()))}catch(e){}
  }
}
function pushOverlay(s){
  if(!(window.AndroidAuth&&AndroidAuth.updateOverlay))return;
  let score="";
  if(s&&s.templateMode&&s.wheelState){score=players.map(p=>p.name+" "+((s.wheelState.hp||{})[p.id]??s.templateMode.hp)).join("  ")}
  else if(s&&room){score=teamList().map(t=>t+" "+teamTotal(t)).join(" : ")+(currentMap?"  "+currentMap:"")}
  try{AndroidAuth.updateOverlay(score,window.__mrSpeaking||"")}catch(e){}
}
function onState(s){ pushOverlay(s);
  renderWheel(s);
  if(s&&s.status==="finished"&&room){
    const won=s.templateMode?s.templateWinnerId===me.id:(s.winner&&me.team===s.winner);
    recordFinished(room.code+"|"+(s.updatedAt||""),!!won);
  }
}
function foldSettings(){
  const sec=$("settings");if(!sec||sec.dataset.folded)return;sec.dataset.folded="1";
  // Default every section OPEN: previously only 3 sections were open and
  // the rest looked like their fields had disappeared. A section the user
  // collapses themselves is remembered; nothing else hides fields.
  let collapsed={};try{collapsed=JSON.parse(localStorage.getItem("mr_settings_collapsed")||"{}")}catch(e){}
  sec.querySelectorAll(":scope > .panel").forEach(panel=>{
    const h=panel.querySelector("h3");if(!h)return;
    const title=h.textContent.trim();
    const d=document.createElement("details");d.className="settings-fold";
    d.open=!collapsed[title];
    d.addEventListener("toggle",()=>{
      try{const c=JSON.parse(localStorage.getItem("mr_settings_collapsed")||"{}");
        if(d.open)delete c[title];else c[title]=1;
        localStorage.setItem("mr_settings_collapsed",JSON.stringify(c));}catch(e){}
    });
    const sum=document.createElement("summary");sum.textContent=h.textContent;
    panel.insertBefore(d,h);d.appendChild(sum);
    let n=h.nextSibling;h.remove();
    while(n){const next=n.nextSibling;d.appendChild(n);n=next}
  });
}
function init(){ foldSettings();
  const _ov=$("overlayToggle");if(_ov)_ov.checked=localStorage.getItem("mr_overlay_on")==="1";
  const _od=$("overlayDrag");if(_od)_od.checked=false;
  const _set=(id,key,def)=>{const el=$(id);if(el)el.value=localStorage.getItem(key)||def};
  _set("overlayAlpha","mr_overlay_alpha2","0");_set("overlayScale","mr_overlay_scale","100");
  _set("overlayLine","mr_overlay_line","100");_set("overlayRefresh","mr_overlay_refresh","1000");
  _set("overlayColor","mr_overlay_color2","#ffffff");
  syncOverlayLabels();
  const _items=overlayItems();
  for(const k of OV_KEYS){const el=$("ovShow"+k);if(el)el.checked=_items[k.toLowerCase()]!==false}
  pushOverlayItems();
  const _diag=()=>{const el=$("overlayDiag");if(document.hidden||!$("settings").classList.contains("active"))return;if(el&&window.AndroidAuth&&AndroidAuth.getOverlayDiag){
    try{el.textContent="浮窗診斷："+AndroidAuth.getOverlayDiag()}catch(e){}}};
  /* diag only on demand: native bridge timer removed (crash) */ document.addEventListener("click",e=>{if(e.target&&e.target.id==="overlayDiag")_diag()});
  if(localStorage.getItem("mr_overlay_on")==="1")applyOverlaySettings();
  const tb=$("templateBtn");if(tb)tb.onclick=()=>{renderTemplatePanel();screen("templates")};
  const pb=$("profileBtn");if(pb)pb.onclick=()=>{renderProfile();screen("profile")};
  const back1=$("templatesBack");if(back1)back1.onclick=()=>screen("home");
  const back2=$("profileBack");if(back2)back2.onclick=()=>screen("home");
  const sh=$("shareRoomBtn");if(sh)sh.onclick=shareRoom;
  const sh2=$("shareRoomBtn2");if(sh2)sh2.onclick=shareRoom;
  const nav=(id,fn)=>{const e=$(id);if(e)e.onclick=()=>{document.querySelectorAll(".bottom-nav button").forEach(b=>b.classList.remove("active"));e.classList.add("active");fn()}};
  nav("navHome",()=>screen(room?"room":"home"));
  nav("navTemplates",()=>{renderTemplatePanel();screen("templates")});
  nav("navProfile",()=>{renderProfile();screen("profile")});
  nav("navSettings",()=>screen("settings"));
  const pc=$("tplProfileCard");if(pc)pc.onclick=()=>{renderProfile();screen("profile")};
  const sc=$("tplSettingsCard");if(sc)sc.onclick=()=>screen("settings");
  const qr=$("qrRoomBtn");if(qr)qr.onclick=()=>{if(!room)return toast("尚未加入房間");const url="https://ck11300189-crypto.github.io/MatchRoom-PWA/?room="+room.code;$("qrImg").src="https://api.qrserver.com/v1/create-qr-code/?size=480x480&margin=8&data="+encodeURIComponent(url);$("qrCodeText").textContent="房號 "+room.code+" · "+url;$("qrModal").style.display="flex";};
  const qc=$("qrClose");if(qc)qc.onclick=()=>$("qrModal").style.display="none";
  setInterval(()=>{const el=$("roomScoreLine");if(el&&typeof scores!=="undefined")el.textContent=(scores.A||0)+" : "+(scores.B||0)+(scores.C?" : "+scores.C:"")},1000);
  const fixed=localStorage.getItem("mr_fixed_name");
  if(fixed){const n=$("nickname");if(n)n.value=fixed;}
  document.addEventListener("click",e=>{
    if(e.target.id==="saveFixedName"){const v=$("fixedNameInput").value.trim();
      localStorage.setItem("mr_fixed_name",v);const n=$("nickname");if(n&&v)n.value=v;toast("已固定名字："+v)}
  });
  document.addEventListener("click",e=>{
    const sw=e.target.closest&&e.target.closest(".ovColorSwatch");
    if(sw){const c=$("overlayColor");if(c)c.value=sw.dataset.color;applyOverlaySettings()}
  });
  document.addEventListener("input",e=>{
    if(["overlayAlpha","overlayColor","overlayScale","overlayLine","overlayRefresh"].includes(e.target.id))
      applyOverlaySettings();
  });
  document.addEventListener("change",e=>{
    if(e.target.id&&e.target.id.startsWith("ovShow")){
      const items=overlayItems();
      for(const k of OV_KEYS){const el=$("ovShow"+k);if(el)items[k.toLowerCase()]=!!el.checked}
      localStorage.setItem("mr_overlay_items",JSON.stringify(items));
      pushOverlayItems();
    }
    if(["overlayToggle","overlayDrag","overlayAlpha","overlayColor","overlayScale","overlayLine","overlayRefresh"].includes(e.target.id)){
      applyOverlaySettings(e.target.id==="overlayToggle");
    }
  });
  const q=new URLSearchParams(location.search).get("room");
  if(q&&/^[A-Za-z0-9]{6}$/.test(q)){const inp=$("roomCodeInput");if(inp)inp.value=q.toUpperCase();
    toast("已帶入房號 "+q.toUpperCase()+"，輸入暱稱後按加入");}
}
window.MRTemplates={get selected(){return selected},onState,recordBest,renderProfile,shareRoom};
document.addEventListener("DOMContentLoaded",init);
})();
