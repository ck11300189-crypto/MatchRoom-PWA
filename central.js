/* MatchRoom 1.2.0 中央地圖管理 / 選圖網格 / 選車模式（增量模組，載入於 app.js 之後） */
(function(){
"use strict";
const ADMIN_EMAIL="tingyuz074@gmail.com";
const APP_VERSION="1.7.4";
const $=id=>document.getElementById(id);
const escHtml=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
let adminMaps=[],adminCars=[],adminVersions=[],editingMapId=null,editingCarId=null;
let carCatalog=null,carUsed=new Set(),carPickState=null,carClassFilter="T",carPoll=null,lastCarRoundKey="",carSearchText="";
/* 1.7.0 年限車（Y 分類或車名含「年限」）／L 系列（L- 開頭）併入 S 聯賽分頁 */
const ANNUAL_CARS=["浴火嘯天","天蓬","神風玉堂","御炎神兵","奔雷聖衛","裂地玄甲","星海幻翼","炎君","蒼瑞","玄月","幻金龍影","燼蛇"];
function isAnnualCar(c){const n=String(c.name||"");return c.car_class==="Y"||n.includes("年限")||ANNUAL_CARS.some(a=>n.includes(a))}
function isLCar(c){const n=String(c.name||"");return /^L[-－]/.test(n)||n.includes("L系列")||/^L[A-Z]/.test(n)}
function carInClass(c,cls){if(cls==="Y")return isAnnualCar(c);if(cls==="S")return c.car_class==="S"||isLCar(c);if(isAnnualCar(c)||isLCar(c))return false;return c.car_class===cls}
function carClassLabel(c){return isAnnualCar(c)?"年限":(c.car_class==="S"||isLCar(c))?"S 聯賽":c.car_class}

/* ---------- 選圖網格 ---------- */
function coverOf(name){return (typeof mapCovers!=="undefined"&&mapCovers[name])||""}
function mapCard(name,opts){
  const stars=Number(mapStars[name])||3,cover=coverOf(name);
  const dis=opts.disabled?" disabled":"",sel=opts.selected?" selected":"";
  return `<button type="button" class="map-card${dis}${sel}" data-map-card="${escHtml(name)}" ${opts.disabled?"disabled":""}>
    <span class="map-cover">${cover?`<img src="${escHtml(cover)}" alt="" loading="lazy" decoding="async" referrerpolicy="no-referrer" onerror="if(!this.dataset.r){this.dataset.r=1;this.src=this.src.split('?')[0]+'?r='+Date.now()}else{this.parentNode.classList.add('cover-broken');this.remove()}">`:""}
    <span class="map-stars">${"★".repeat(stars)}</span>${customMaps.includes(name)?'<span class="map-src">自訂</span>':""}</span>
    <span class="map-name">${escHtml(name)}</span></button>`;
}
function renderMapGrid(){
  const grid=$("mapGrid");if(!grid)return;
  const select=$("mapSelect");
  const show=select&&select.style.display!=="none";
  const wrap=$("mapGridWrap");if(wrap)wrap.style.display=show?"":"none";
  if(!show)return;
  const minStars=Number($("mapStarFilter")?.value||1);
  const used=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map),...Object.values((typeof modeState!=="undefined"&&modeState&&modeState.kingPicks)||{})];
  const hardOnly=(typeof matchPhase!=="undefined"&&matchPhase==="overtime_pick"&&sortedMaps().some(m=>(Number(mapStars[m])||3)>=5&&!used.includes(m)));
  const names=sortedMaps().filter(m=>(Number(mapStars[m])||3)>=(hardOnly?5:minStars));
  const ban=window.currentBanStep||null;
  const banOk=m=>!ban||ban.relaxed||(ban.banRange==="high"?(Number(mapStars[m])||3)>=5:(Number(mapStars[m])||3)<5);
  const sig=names.join(",")+"|"+used.join(",")+"|"+(hardOnly?"hard":"")+"|"+select.value+"|"+select.disabled+"|"+minStars+"|"+Object.keys(mapCovers).length+"|"+(ban?ban.banRange+ban.relaxed:"");
  if(grid.dataset.sig===sig)return;grid.dataset.sig=sig;
  grid.innerHTML=names.map(m=>mapCard(m,{disabled:used.includes(m)||select.disabled||!banOk(m),selected:select.value===m})).join("")
    ||'<small class="muted">沒有符合星級的地圖</small>';
  grid.querySelectorAll("[data-map-card]").forEach(b=>b.onclick=()=>{
    select.value=b.dataset.mapCard;grid.dataset.sig="";renderMapGrid();
  });
}
function renderLibraryGrid(){
  const list=$("mapLibraryList");if(!list||!list.children.length)return;
  // 在既有條列上方插入封面網格預覽（保留原條列的移除功能）
  let prev=$("mapLibraryGrid");
  if(!prev){prev=document.createElement("div");prev.id="mapLibraryGrid";prev.className="map-grid";list.parentNode.insertBefore(prev,list);}
  const sig=mapPool.join(",")+"|"+Object.keys(mapCovers).length+"|"+customMaps.join(",");
  if(prev.dataset.sig===sig)return;prev.dataset.sig=sig;
  prev.innerHTML=sortedMaps().map(m=>mapCard(m,{disabled:true})).join("");
}

/* ---------- 選車 ---------- */
/* 常用車：localStorage 記錄選車次數，選車清單依本人選過次數降序（同次數維持原順序） */
const CAR_USE_KEY="mr_car_use_counts";
function carUseCounts(){try{return JSON.parse(localStorage.getItem(CAR_USE_KEY)||"{}")}catch(e){return{}}}
function bumpCarUse(id){const m=carUseCounts();m[id]=(m[id]||0)+1;try{localStorage.setItem(CAR_USE_KEY,JSON.stringify(m))}catch(e){}}
function carRoundKey(){return round+"|"+(currentMap||"")}
function carSegment(){return round<=(typeof totalRounds!=="undefined"?totalRounds:7)?"main":"overtime"}
async function loadCars(){
  if(carCatalog)return carCatalog;
  try{carCatalog=await rpc("get_official_cars",{})||[]}catch(e){carCatalog=[]}
  return carCatalog;
}
async function refreshCarPanel(){
  const panel=$("carPanel");if(!panel)return;
  const racing=["initial_maps","score_map_active","three_map_active","template_active","asia_map_active"].includes(matchPhase);
  const show=!!carModeEnabled&&racing&&!!room&&!me.spectator;
  panel.style.display=show?"":"none";
  if(!show)return;
  const key=carRoundKey();
  if(key!==lastCarRoundKey){lastCarRoundKey=key;carPickState=null;}
  try{
    await loadCars();
    const [used,picks]=await Promise.all([
      rpc("get_my_used_cars",{p_code:room.code,p_token:me.token,p_segment:carSegment()}),
      rpc("get_car_picks",{p_code:room.code,p_token:me.token,p_round_key:key})]);
    carUsed=new Set(Array.isArray(used)?used:[]);
    carPickState=picks;
  }catch(e){$("carStatus").textContent="選車資料載入失敗："+e.message;return}
  renderCarPanel();
}
let lastCarRenderSig="";
function renderCarPanel(force){
  const st0=carPickState||{};
  const sig=JSON.stringify([carClassFilter,carSearchText,st0.revealed,st0.picked_player_ids,(st0.picks||[]).map(p=>p.player_id+p.car_id),[...carUsed].sort(),(carCatalog||[]).length,templateMode&&wheelState?wheelState.banPlayerId:""]);
  if(!force&&sig===lastCarRenderSig)return;lastCarRenderSig=sig;
  const st=carPickState||{revealed:false,picked_player_ids:[],picks:[],total_players:players.length};
  const myPick=(st.picks||[]).find(p=>p.player_id===me.id);
  $("carStatus").textContent=st.revealed?"全員已選完，公佈結果："
    :`已選 ${st.picked_player_ids.length}／${st.total_players} 人${myPick?"，你已選："+myPick.car_name:"，請選一輛車"}（全員選完才公佈）`;
  const classes=["T","A","B","C","D","S","Y","M2","M1"];
  $("carClassTabs").innerHTML=classes.map(c=>`<button type="button" class="car-tab${c===carClassFilter?" active":""}" data-car-class="${c}">${c==="S"?"S 聯賽":c==="Y"?"年限":c}</button>`).join("");
  {const si=$("carSearch");if(si&&!si.dataset.wired){si.dataset.wired="1";si.addEventListener("input",()=>{carSearchText=si.value;renderCarPanel(true)});}}
  $("carClassTabs").querySelectorAll("[data-car-class]").forEach(b=>b.onclick=()=>{carClassFilter=b.dataset.carClass;renderCarPanel(true)});
  const useCounts=carUseCounts();
  const banCls=(typeof templateMode!=="undefined"&&templateMode&&wheelState&&wheelState.banPlayerId===me.id)?templateMode.banClass:null;
  const q=carSearchText.trim().toLowerCase();
  const list=(carCatalog||[]).filter(c=>(q?String(c.name||"").toLowerCase().includes(q):carInClass(c,carClassFilter))&&c.car_class!==banCls)
    .map((c,i)=>[c,i]).sort((a,b)=>((useCounts[b[0].id]||0)-(useCounts[a[0].id]||0))||(a[1]-b[1])).map(x=>x[0]);
  $("carList").innerHTML=list.map(c=>{
    const used=carUsed.has(c.id)&&(!myPick||myPick.car_id!==c.id);
    const mine=myPick&&myPick.car_id===c.id;
    return `<button type="button" class="car-item${mine?" selected":""}" data-car-id="${escHtml(c.id)}" ${used||st.revealed?"disabled":""}>${escHtml(c.name)}${q?` <small class="muted">[${carClassLabel(c)}]</small>`:""}${(useCounts[c.id]||0)>0?` <small class="muted">常用×${useCounts[c.id]}</small>`:""}${used?"（已用過）":""}</button>`;
  }).join("")||`<small class="muted">${q?"搜尋不到符合的賽車":"此分類尚無車輛（管理員可在控制台新增）"}</small>`;
  $("carList").querySelectorAll("[data-car-id]").forEach(b=>b.onclick=async()=>{
    try{await rpc("submit_car_pick",{p_code:room.code,p_token:me.token,p_round_key:carRoundKey(),p_segment:carSegment(),p_car_id:b.dataset.carId});
      bumpCarUse(b.dataset.carId);toast("已選車，等待全員選完公佈");await refreshCarPanel();
    }catch(e){toast("選車失敗："+e.message)}
  });
  $("carRevealed").innerHTML=st.revealed?(st.picks||[]).map(p=>{
    const pl=players.find(x=>x.id===p.player_id);
    return `<div class="scoreline"><span>${escHtml(pl?pl.name:p.player_id)}</span><b>${escHtml(p.car_name)}</b></div>`;
  }).join(""):"";
}

/* ---------- 管理員控制台 ---------- */
function isAdminUser(){return (window.MRAuth?.user?.email||"").toLowerCase()===ADMIN_EMAIL}
let adminEntryCache={email:"",ok:false,at:0};
async function refreshAdminEntry(){
  const panel=$("adminEntryPanel");if(!panel)return;
  if(!isAdminUser()){panel.style.display="none";return}
  const email=(window.MRAuth?.user?.email||"").toLowerCase();
  if(adminEntryCache.email===email&&Date.now()-adminEntryCache.at<300000){panel.style.display=adminEntryCache.ok?"":"none";return}
  try{const ok=await rpc("matchroom_is_admin",{});adminEntryCache={email,ok:!!ok,at:Date.now()};panel.style.display=ok?"":"none";}
  catch(e){panel.style.display="none"}
}
function adminTab(name){
  document.querySelectorAll("[data-admin-tab]").forEach(b=>b.classList.toggle("active",b.dataset.adminTab===name));
  ["overview","maps","cars","versions","feedback","announce"].forEach(t=>{const el=$("adminTab-"+t);if(el)el.style.display=t===name?"":"none"});
}
async function loadAdmin(){
  try{
    const [ov,maps,cars,vers]=await Promise.all([
      rpc("admin_get_overview",{}),rpc("admin_list_maps",{}),rpc("admin_list_cars",{}),rpc("admin_list_versions",{})]);
    adminMaps=Array.isArray(maps)?maps:[];adminCars=Array.isArray(cars)?cars:[];adminVersions=Array.isArray(vers)?vers:[];
    $("adminOverview").innerHTML=
      `<div class="scoreline"><span>官方地圖</span><b>${ov.maps??adminMaps.length} 張</b></div>
       <div class="scoreline"><span>全圖池 / 聯賽圖池</span><b>${ov.pool_all??"-"} / ${ov.pool_league??"-"} 張</b></div>
       <div class="scoreline"><span>車輛</span><b>${ov.cars??adminCars.length} 輛</b></div>
       <div class="scoreline"><span>最新發布版本</span><b>${ov.latest_version?("v"+ov.latest_version):"尚未發布"}</b></div>
       <small class="muted">發布新版本只影響之後建立的新房間；舊房間與房主自訂圖不受影響。</small>`;
    renderAdminMaps();renderAdminCars();renderAdminVersions();loadDeviceStats();loadFeedback();loadAnnouncements();
  }catch(e){toast("控制台載入失敗："+e.message)}
}
function renderAdminMaps(){
  const q=($("adminMapSearch")?.value||"").trim();
  const rows=adminMaps.filter(m=>!q||m.name.includes(q));
  $("adminMapList").innerHTML=rows.map(m=>`<div class="admin-row">
    ${m.cover_url?`<img class="admin-thumb" src="${escHtml(m.cover_url)}" alt="" onerror="this.remove()">`:'<span class="admin-thumb"></span>'}
    <span class="admin-row-main"><b>${escHtml(m.name)}</b><small>${"★".repeat(m.stars)} ${m.enabled?"":"· 已停用"}</small></span>
    <label><input type="checkbox" data-pool="all" data-id="${m.id}" ${m.pools?.all?.enabled?"checked":""}> 全圖</label>
    <label><input type="checkbox" data-pool="league" data-id="${m.id}" ${m.pools?.league?.enabled?"checked":""}> 聯賽</label>
    <button type="button" class="secondary small" data-edit-map="${m.id}">編輯</button>
    <button type="button" class="secondary small" data-del-map="${m.id}">刪除</button></div>`).join("")
    ||'<small class="muted">尚無官方地圖，請先執行 seed SQL 或在下方新增。</small>';
  $("adminMapList").querySelectorAll("[data-pool]").forEach(cb=>cb.onchange=async()=>{
    try{await rpc("admin_set_pool",{p_pool:cb.dataset.pool,p_map_id:cb.dataset.id,p_enabled:cb.checked,p_sort_order:0});
      toast("已更新池設定（發布後新房間生效）");await loadAdmin();
    }catch(e){toast(e.message);cb.checked=!cb.checked}
  });
  $("adminMapList").querySelectorAll("[data-edit-map]").forEach(b=>b.onclick=()=>{
    const m=adminMaps.find(x=>x.id===b.dataset.editMap);if(!m)return;
    editingMapId=m.id;$("adminMapName").value=m.name;$("adminMapStars").value=String(m.stars);
    $("adminMapCover").value=m.cover_url||"";$("adminMapEnabled").checked=!!m.enabled;
    $("adminMapFormTitle").textContent="編輯地圖："+m.name;$("adminMapFormTitle").scrollIntoView({behavior:"smooth"});toast("已載入編輯表單（在下方）");
  });
  $("adminMapList").querySelectorAll("[data-del-map]").forEach(b=>b.onclick=async()=>{
    const m=adminMaps.find(x=>x.id===b.dataset.delMap);
    if(!confirm(`確定刪除官方地圖「${m?.name}」？此動作無法復原（已建立的房間不受影響）。`))return;
    try{await rpc("admin_delete_map",{p_id:b.dataset.delMap});toast("已刪除");await loadAdmin()}catch(e){toast(e.message)}
  });
}
function renderAdminCars(){
  $("adminCarList").innerHTML=adminCars.map(c=>`<div class="admin-row">
    <span class="admin-row-main"><b>${escHtml(c.name)}</b><small>${escHtml(c.car_class)}${c.enabled?"":" · 已停用"}</small></span>
    <button type="button" class="secondary small" data-edit-car="${c.id}">編輯</button>
    <button type="button" class="secondary small" data-del-car="${c.id}">刪除</button></div>`).join("")
    ||'<small class="muted">尚無車輛，請在下方新增。</small>';
  $("adminCarList").querySelectorAll("[data-edit-car]").forEach(b=>b.onclick=()=>{
    const c=adminCars.find(x=>x.id===b.dataset.editCar);if(!c)return;
    editingCarId=c.id;$("adminCarName").value=c.name;$("adminCarClass").value=c.car_class;
    $("adminCarEnabled").checked=!!c.enabled;$("adminCarFormTitle").textContent="編輯車輛："+c.name;$("adminCarFormTitle").scrollIntoView({behavior:"smooth"});toast("已載入編輯表單（在下方）");
  });
  $("adminCarList").querySelectorAll("[data-del-car]").forEach(b=>b.onclick=async()=>{
    const c=adminCars.find(x=>x.id===b.dataset.delCar);
    if(!confirm(`確定刪除車輛「${c?.name}」？`))return;
    try{await rpc("admin_delete_car",{p_id:b.dataset.delCar});toast("已刪除");await loadAdmin()}catch(e){toast(e.message)}
  });
}
function renderAdminVersions(){
  $("adminVersionList").innerHTML=adminVersions.map(v=>`<div class="admin-row">
    <span class="admin-row-main"><b>v${v.version}</b><small>${escHtml(v.published_at||"")} · ${escHtml(v.note||"")}
    ${v.diff?`新增 ${(v.diff.added||[]).length}／移除 ${(v.diff.removed||[]).length}／變更 ${(v.diff.changed||[]).length}`:""}</small></span>
    <button type="button" class="secondary small" data-restore="${v.version}">回復此版本</button></div>`).join("")
    ||'<small class="muted">尚無發布版本。</small>';
  $("adminVersionList").querySelectorAll("[data-restore]").forEach(b=>b.onclick=async()=>{
    if(!confirm(`確定回復到 v${b.dataset.restore}？將以該版本內容發布一個新版本（只影響新房間）。`))return;
    try{const r=await rpc("admin_restore_version",{p_version:Number(b.dataset.restore)});
      toast("已回復並發布 v"+(r?.version??""));await loadAdmin();
    }catch(e){toast(e.message)}
  });
}
/* 封面圖上傳裁切：16:9、640x360、JPEG 壓縮後以 data URL 存入 cover_url（免 Storage 設定） */
function cropCoverFile(file){
  return new Promise((resolve,reject)=>{
    const img=new Image();const url=URL.createObjectURL(file);
    img.onload=()=>{URL.revokeObjectURL(url);
      const W=640,H=360,canvas=document.createElement("canvas");canvas.width=W;canvas.height=H;
      const scale=Math.max(W/img.width,H/img.height),w=img.width*scale,h=img.height*scale;
      canvas.getContext("2d").drawImage(img,(W-w)/2,(H-h)/2,w,h);
      resolve(canvas.toDataURL("image/jpeg",0.82));};
    img.onerror=reject;img.src=url;
  });
}
function bindAdmin(){
  document.querySelectorAll("[data-admin-tab]").forEach(b=>b.onclick=()=>adminTab(b.dataset.adminTab));
  $("openAdmin")?.addEventListener("click",async()=>{screen("admin");adminTab("overview");await loadAdmin()});
  $("adminBack")?.addEventListener("click",()=>screen("settings"));
  $("adminMapSearch")?.addEventListener("input",renderAdminMaps);
  $("adminCoverFile")?.addEventListener("change",async e=>{
    const f=e.target.files?.[0];if(!f)return;
    try{$("adminMapCover").value=await cropCoverFile(f);toast("封面已裁切為 16:9（640×360）")}
    catch(err){toast("圖片讀取失敗")}
  });
  $("adminSaveMap")?.addEventListener("click",async()=>{
    const name=$("adminMapName").value.trim();if(!name)return toast("請輸入地圖名稱");
    try{await rpc("admin_upsert_map",{p_id:editingMapId,p_name:name,p_stars:Number($("adminMapStars").value),
      p_cover_url:$("adminMapCover").value.trim()||null,p_enabled:$("adminMapEnabled").checked});
      editingMapId=null;$("adminMapFormTitle").textContent="新增地圖";
      $("adminMapName").value="";$("adminMapCover").value="";toast("已儲存（發布後新房間生效）");await loadAdmin();
    }catch(e){toast(e.message)}
  });
  $("adminSaveCar")?.addEventListener("click",async()=>{
    const name=$("adminCarName").value.trim();if(!name)return toast("請輸入車名");
    try{await rpc("admin_upsert_car",{p_id:editingCarId,p_name:name,p_car_class:$("adminCarClass").value,
      p_enabled:$("adminCarEnabled").checked,p_sort_order:0});
      editingCarId=null;$("adminCarFormTitle").textContent="新增車輛";$("adminCarName").value="";
      carCatalog=null;toast("已儲存車輛");await loadAdmin();
    }catch(e){toast(e.message)}
  });
  $("announcePublish")?.addEventListener("click",async()=>{
    const title=$("announceTitle").value.trim(),content=$("announceContent").value.trim();
    if(!title||!content)return toast("請輸入通知標題與內容");
    const type=$("announceTargetType").value,ver=$("announceTargetVersion").value.trim();
    if(type!=="all"&&!/^\d+(\.\d+){1,2}$/.test(ver))return toast("請輸入目標版本，例如 1.4.7");
    try{await rpc("admin_publish_announcement",{p_title:title,p_content:content,
      p_target_type:type,p_target_version:type==="all"?null:ver,
      p_force:$("announceForce").checked});
      $("announceTitle").value="";$("announceContent").value="";toast("通知已發布");await loadAnnouncements();
    }catch(e){toast("發布失敗："+e.message)}
  });
  $("adminPublish")?.addEventListener("click",async()=>{
    if(!confirm("確定發布新版本？新房間將使用此版本地圖池，舊房間不受影響。"))return;
    try{const r=await rpc("admin_publish_version",{p_note:$("adminPublishNote").value.trim()||null});
      toast("已發布 v"+(r?.version??""));await loadAdmin();
    }catch(e){toast(e.message)}
  });
}

/* ---------- 房間設定：選車模式開關 ---------- */
function bindRoomCarToggle(){
  const t=$("carModeToggle");if(!t)return;
  t.checked=!!carModeEnabled;
  t.onchange=async()=>{
    if(!isRoomOwner()){t.checked=!!carModeEnabled;return toast("只有房主可以修改選車模式")}
    carModeEnabled=t.checked;await pushState();toast(carModeEnabled?"已開啟選車模式":"已關閉選車模式");
  };
}

/* ---------- App 更新提示 ---------- */
async function checkUpdate(){
  const el=$("updateStatus");if(!el)return;
  try{
    const r=await fetch("https://raw.githubusercontent.com/ck11300189-crypto/MatchRoom-PWA/main/version.json?t="+Date.now());
    if(!r.ok)throw new Error("no version info");
    const info=await r.json();const tag=String(info.version||"").replace(/^v/,"");
    const newer=tag&&tag.localeCompare(APP_VERSION,undefined,{numeric:true})>0;
    const url=info.downloadUrl||"https://drive.google.com/drive/folders/1Dpa8_YUdoRDEzfGulnI118qHOlQY3QY4";
    el.innerHTML=newer?`目前版本 v${APP_VERSION}，有新版 v${escHtml(tag)}。<br>更新內容：${escHtml(info.changelog||"")}<br><a href="${escHtml(url)}" target="_blank" rel="noopener" id="updateDownloadLink">前往下載新版 APK</a>`
      :`目前版本 v${APP_VERSION}，已是最新。`;
    const dl=$("updateDownloadLink");
    if(dl)dl.onclick=e=>{if(window.AndroidAuth&&AndroidAuth.openUrl){e.preventDefault();AndroidAuth.openUrl(url);}};
  }catch(e){el.textContent=`目前版本 v${APP_VERSION}（更新檢查暫時無法連線）`}
}

/* ---------- 匿名裝置 ID（統計與反饋共用） ----------
   Android：原生橋接回傳 Android ID 的 SHA-256 雜湊，重裝不變、去重；
   網頁：沿用 localStorage 隨機 ID。舊隨機 ID 僅供後端合併刪除。 */
function legacyDeviceId(){return localStorage.getItem("mr_device_id")||null}
function deviceId(){
  try{
    const stable=window.AndroidAuth&&AndroidAuth.getStableDeviceId&&AndroidAuth.getStableDeviceId();
    if(stable)return stable;
  }catch(e){}
  let id=legacyDeviceId();
  if(!id){id=(crypto.randomUUID?crypto.randomUUID():"d"+Date.now().toString(36)+Math.random().toString(36).slice(2,12));
    localStorage.setItem("mr_device_id",id);}
  return id;
}
/* ---------- 意見反饋 ---------- */
function bindFeedback(){
  const btn=$("feedbackSubmit");if(!btn)return;
  btn.onclick=async()=>{
    const content=($("feedbackContent")?.value||"").trim();
    if(!content)return toast("請先輸入反饋內容");
    btn.disabled=true;
    try{
      await rpc("submit_feedback",{p_type:$("feedbackType").value,p_content:content,
        p_nickname:($("feedbackNickname")?.value||"").trim()||null,
        p_app_version:APP_VERSION,p_platform:(window.AndroidAuth?"android":"web"),
        p_device_id:deviceId()});
      $("feedbackContent").value="";toast("謝謝你的反饋！已送出");
    }catch(e){toast("送出失敗，請稍後再試")}
    btn.disabled=false;
  };
}
const FEEDBACK_TYPE={bug:"Bug 回報",feature:"功能建議",other:"其他"};
async function loadFeedback(){
  const el=$("adminFeedbackList");if(!el)return;
  try{
    const rows=await rpc("admin_list_feedback",{});
    const list=Array.isArray(rows)?rows:[];
    const unread=list.filter(f=>!f.is_read).length;
    const badge=$("adminFeedbackUnread");if(badge)badge.textContent=unread?`（${unread} 未讀）`:"";
    el.innerHTML=list.map(f=>`<div class="admin-row">
      <span class="admin-row-main"><b>${f.is_read?"":"● "}${escHtml(FEEDBACK_TYPE[f.type]||f.type)}</b>
      <small>${escHtml(new Date(f.created_at).toLocaleString("zh-TW"))} · v${escHtml(f.app_version||"?")} · ${escHtml(f.platform||"")}${f.nickname?" · "+escHtml(f.nickname):""}</small>
      <span>${escHtml(f.content)}</span></span>
      ${f.is_read?"":`<button type="button" class="secondary small" data-feedback-read="${f.id}">標記已讀</button>`}</div>`).join("")
      ||'<small class="muted">尚無反饋。</small>';
    el.querySelectorAll("[data-feedback-read]").forEach(b=>b.onclick=async()=>{
      try{await rpc("admin_mark_feedback_read",{p_id:b.dataset.feedbackRead});await loadFeedback()}
      catch(e){toast(e.message)}
    });
  }catch(e){el.innerHTML='<small class="muted">反饋尚未啟用（需先執行 migration_1.4.7.sql）。</small>'}
}

/* ---------- 匿名裝置統計（穩定 ID 去重，每天最多回報一次；版本/ID 變更立刻回報） ----------
   測試版（-test）完全不回報，不計入裝置統計。 */
async function reportDevice(){
  try{
    if(/-test\b/.test(APP_VERSION))return;
    const id=deviceId();
    const legacy=legacyDeviceId();
    const today=new Date().toLocaleDateString("en-CA");
    const reported=localStorage.getItem("mr_device_reported")||"";
    const [reportedDate,reportedVersion,reportedId]=reported.split("|");
    if(reportedDate===today&&reportedVersion===APP_VERSION&&reportedId===id)return;
    await rpc("report_device",{p_device_id:id,
      p_platform:(window.AndroidAuth?"android":"web"),p_version:APP_VERSION,
      p_legacy_device_id:(legacy&&legacy!==id)?legacy:null});
    localStorage.setItem("mr_device_reported",today+"|"+APP_VERSION+"|"+id);
  }catch(e){/* 統計未啟用或離線時默默略過，下次開啟再試 */}
}
async function loadDeviceStats(){
  const el=$("adminDeviceStats");if(!el)return;
  try{
    const s=await rpc("admin_device_stats",{});
    if(s&&s.by_version)for(const k of Object.keys(s.by_version))if(/-test/.test(k))delete s.by_version[k];
    const dist=o=>Object.entries(o||{}).sort((a,b)=>b[1]-a[1])
      .map(([k,v])=>`${escHtml(k||"未知")}：${v}`).join("、")||"—";
    // 版本依大版本（major.minor）分欄，點開看明細；每個有人數的正式版都出現，完全沒人的不顯示
    const groups={};
    for(const [ver,c] of Object.entries(s.by_version||{})){
      if(/-(test|beta)/.test(ver)||!(c>0))continue;
      const m=String(ver).match(/^(\d+)\.(\d+)/);
      const g=m?m[1]+"."+m[2]:"其他";
      (groups[g]=groups[g]||{total:0,items:[]}).total+=c;
      groups[g].items.push([ver,c]);
    }
    const verCmp=(a,b)=>String(b).localeCompare(String(a),undefined,{numeric:true});
    const versionRows=Object.entries(groups).filter(([,v])=>v.total>0).sort((a,b)=>verCmp(a[0],b[0]))
      .map(([g,v])=>`<details class="version-group"><summary><span>${escHtml(g)} 版</span><b>${v.total} 台</b></summary>${
        v.items.sort((a,b)=>verCmp(a[0],b[0]))
          .map(([ver,c])=>`<div class="scoreline version-detail"><span>${escHtml(ver)}</span><b>${c} 台</b></div>`).join("")}</details>`).join("")
      ||'<div class="scoreline"><span>版本分布</span><b>—</b></div>';
    el.innerHTML=
      `<div class="scoreline"><span>總裝置數</span><b>${s.total??0} 台</b></div>
       <div class="scoreline"><span>今日活躍</span><b>${s.today??0} 台</b></div>
       <div class="scoreline"><span>近 7 天活躍</span><b>${s.last_7d??0} 台</b></div>
       <div class="scoreline"><span>平台分布</span><b>${dist(s.by_platform)}</b></div>
       ${versionRows}
       <small class="muted">匿名裝置 ID 統計（Android 重裝不重複計、測試版不計），網頁版與 App 各算一台。點大版本列可展開明細。</small>`;
  }catch(e){el.innerHTML='<small class="muted">裝置統計尚未啟用（需先執行 migration_1.4.5.sql）。</small>'}
}



/* ---------- 自製對話框（淺色液態玻璃，更新提示/管理員通知共用） ---------- */
function mrDialog({badge,title,body,okText="立即更新",cancelText="稍後"}){
  return new Promise(resolve=>{
    const old=$("mrDialog");if(old)old.remove();
    const wrap=document.createElement("div");wrap.id="mrDialog";wrap.className="mr-dialog-backdrop";
    wrap.innerHTML=`<div class="mr-dialog-card" role="dialog" aria-modal="true">
      ${badge?`<div class="mr-dialog-badge">${escHtml(badge)}</div>`:""}
      <h3 class="mr-dialog-title">${escHtml(title)}</h3>
      <div class="mr-dialog-body">${escHtml(body).replace(/\n/g,"<br>")}</div>
      <div class="mr-dialog-actions">
        <button type="button" class="secondary" id="mrDialogCancel">${escHtml(cancelText)}</button>
        <button type="button" class="primary" id="mrDialogOk">${escHtml(okText)}</button>
      </div></div>`;
    document.body.appendChild(wrap);
    requestAnimationFrame(()=>wrap.classList.add("show"));
    const done=v=>{wrap.classList.remove("show");setTimeout(()=>wrap.remove(),180);resolve(v)};
    wrap.querySelector("#mrDialogOk").onclick=()=>done(true);
    wrap.querySelector("#mrDialogCancel").onclick=()=>done(false);
    wrap.onclick=e=>{if(e.target===wrap)done(false)};
  });
}
window.MRDialog=mrDialog;

/* ---------- 管理員版本通知 ---------- */
const ANNOUNCE_TARGET={all:"全部版本",exact:"指定版本",below:"低於版本"};
async function loadAnnouncements(){
  const el=$("adminAnnounceList");if(!el)return;
  try{
    const rows=await rpc("admin_list_announcements",{});
    const list=Array.isArray(rows)?rows:[];
    el.innerHTML=list.map(a=>`<div class="admin-row">
      <span class="admin-row-main"><b>${a.is_active?"":"（已停用）"}${escHtml(a.title)}</b>
      <small>${escHtml(new Date(a.created_at).toLocaleString("zh-TW"))} · ${ANNOUNCE_TARGET[a.target_type]||a.target_type}${a.target_version?" "+escHtml(a.target_version):""}${a.force_popup?" · 強制跳窗":""}</small>
      <span>${escHtml(a.content)}</span></span>
      <button type="button" class="secondary small" data-announce-toggle="${a.id}" data-active="${a.is_active?0:1}">${a.is_active?"停用":"啟用"}</button></div>`).join("")
      ||'<small class="muted">尚無通知。</small>';
    el.querySelectorAll("[data-announce-toggle]").forEach(b=>b.onclick=async()=>{
      try{await rpc("admin_set_announcement_active",{p_id:b.dataset.announceToggle,p_active:b.dataset.active==="1"});
        await loadAnnouncements()}catch(e){toast(e.message)}
    });
  }catch(e){el.innerHTML='<small class="muted">通知尚未啟用（需先執行 migration_1.4.9.sql）。</small>'}
}
/* 冷啟動拉取適用通知：符合版本就跳窗；關閉後同一則不再跳，強制跳窗每次都跳 */
async function checkAnnouncements(){
  try{
    const rows=await rpc("get_announcements",{p_version:APP_VERSION});
    const list=Array.isArray(rows)?rows:[];
    let dismissed=[];try{dismissed=JSON.parse(localStorage.getItem("mr_announce_dismissed")||"[]")}catch(e){}
    for(const a of list){
      if(!a.force_popup&&dismissed.includes(a.id))continue;
      const go=await mrDialog({badge:a.force_popup?"重要通知":"通知",title:a.title,body:a.content});
      if(!a.force_popup&&!dismissed.includes(a.id)){
        dismissed.push(a.id);
        try{localStorage.setItem("mr_announce_dismissed",JSON.stringify(dismissed.slice(-50)))}catch(e){}
      }
      if(go){
        let url="https://drive.google.com/drive/folders/1Dpa8_YUdoRDEzfGulnI118qHOlQY3QY4";
        try{const r=await fetch("https://raw.githubusercontent.com/ck11300189-crypto/MatchRoom-PWA/main/version.json?t="+Date.now());
          const info=await r.json();if(info.downloadUrl)url=info.downloadUrl;}catch(e){}
        if(window.AndroidAuth&&AndroidAuth.openUrl)AndroidAuth.openUrl(url);
        else window.open(url,"_blank");
      }
    }
  }catch(e){/* 通知未啟用或離線時默默略過 */}
}

function onRender(){renderMapGrid();renderLibraryGrid();refreshCarPanel();bindRoomCarToggle();}
document.addEventListener("DOMContentLoaded",()=>{
  bindAdmin();bindFeedback();refreshAdminEntry();checkUpdate();reportDevice();setTimeout(checkAnnouncements,3500);
  $("mapStarFilter")?.addEventListener("change",()=>{const g=$("mapGrid");if(g)g.dataset.sig="";renderMapGrid()});
  setInterval(()=>{if(document.hidden)return;const m=$("match");if(!m||!m.classList.contains("active"))return;renderMapGrid();if(carModeEnabled)refreshCarPanel()},2000);
});
window.MRCentral={onRender,refreshAdminEntry,APP_VERSION};
})();

