const $=id=>document.getElementById(id);
const DEFAULT_URL="https://kmblmmwcdqckolgxksyv.supabase.co";
const DEFAULT_KEY="sb_publishable_YNewY1g0fki6-5Ha-N70aQ_1xLG9jg1";
let me={name:"玩家",team:null,id:null,spectator:false},room=null,round=1,players=[],spectators=[],scores={},chatTeam="A",chat=[],bestFinish={A:null,B:null},mapPicks=[],raceTimes=[];
let overtimeThreshold=6;
let roomState=null, pollHandle=null, syncing=false, refreshing=false, lastRemoteAt=0;
let lastPlayersSignature="", lastMapSignature="", lastChatSignature="", lastResultsSignature="";
let mapCovers={},customMaps=[],officialPool="all",officialVersion=null,carModeEnabled=false;
let matchPhase="waiting", initialMapIndex=0, currentMap=null, scoreMapPicks=[], tiePickTeam=null, resultMapKey=null;
const officialMapPreset = [
  {stars:7,names:["山海畫境","極速空港"]},
  {stars:6,names:["美洲大峽谷","蘇格蘭場"]},
  {stars:5,names:["秋名山","莫高窟","亞特蘭蒂斯","反向亞特蘭蒂斯","老街工地","赤城紅葉","雪境裂淵","火星基地","西部礦山"]},
  {stars:4,names:["西湖","長城","1號公路","TROY-零號實驗場","千戶苗寨","疾風機場","決戰！雪山之巔","夢回古蜀","極速航天城","神都千古恆照","流觴曲水","端午競渡","泰坦之巔","雲湧天門","心淵"]},
  {stars:3,names:["11城","北海漁場","TROY-熔煉車間","一路向黔","阿爾法總部","決戰！海濱之眼","天宮尋夢","特洛伊環城","龍晶湖","絕色江西","霧山五行","浪漫海濱","踏雪尋春"]}
];
const officialMaps=officialMapPreset.flatMap(g=>g.names.map(name=>({name,stars:g.stars})));
const officialMapNames=officialMaps.map(x=>x.name);
let mapPool=[...officialMapNames], mapStars=Object.fromEntries(officialMaps.map(x=>[x.name,x.stars]));
const demoMapPreset=Array.from({length:10},(_,i)=>`地圖 ${i+1}`);
const mapDraftOrder=[
  {team:"A",action:"pick",label:"A 隊選圖"},
  {team:"B",action:"pick",label:"B 隊選圖"},
  {team:"B",action:"ban",label:"B 隊 Ban 圖"},
  {team:"A",action:"ban",label:"A 隊 Ban 圖"},
  {team:"B",action:"ban",label:"B 隊 Ban 圖"},
  {team:"A",action:"ban",label:"A 隊 Ban 圖"}
];
let lastMapPromptKey="";
function toast(s){const t=$("toast");t.textContent=s;t.classList.add("show");setTimeout(()=>t.classList.remove("show"),2100)}
function screen(id){document.querySelectorAll(".screen").forEach(x=>x.classList.remove("active"));$(id).classList.add("active")}
function code(){return Math.random().toString(36).slice(2,8).toUpperCase()}
function newId(){return (crypto.randomUUID?crypto.randomUUID():"mr-"+Date.now()+Math.random().toString(36).slice(2))}
function newToken(){const a=new Uint8Array(32);crypto.getRandomValues(a);return Array.from(a,x=>x.toString(16).padStart(2,"0")).join("")}
function apiBase(){return ($("supabaseUrl").value.trim()||localStorage.getItem("mr_url")||DEFAULT_URL).replace(/\/+$/," ").trim().replace(/\/rest\/v1$/i,"")}
function apiKey(){return $("supabaseKey").value.trim()||localStorage.getItem("mr_key")||DEFAULT_KEY}
async function rpc(name,args){await (window.MRAuth?.ready||Promise.resolve());const base=apiBase(),key=apiKey();if(!base||!key)throw Error("請先設定 Supabase URL 和 Publishable key");const bearer=(await window.MRAuth?.getAccessToken?.())||window.MRAuth?.accessToken||key;const r=await fetch(base+"/rest/v1/rpc/"+name,{method:"POST",headers:{"apikey":key,"Authorization":"Bearer "+bearer,"Content-Type":"application/json"},body:JSON.stringify(args)});let body;const _t=await r.text();try{body=_t?JSON.parse(_t):null}catch{body={message:_t}}if(!r.ok)throw Error(body.message||body.error_description||"Supabase 連線失敗（HTTP "+r.status+")");return body}
function snapshot(){return {players,spectators,scores,round,chat,bestFinish,mapPicks,scoreMapPicks,tiePickTeam,mapPool,mapStars,raceTimes,overtimeThreshold,mapCovers,customMaps,officialPool,officialVersion,carModeEnabled,status:roomState?.status||"waiting",matchPhase,initialMapIndex,currentMap,updatedAt:Date.now()}}
function applyState(s){
  if(!s)return;
  const oldPlayers=JSON.stringify(players),oldMaps=JSON.stringify([mapPool,mapStars]),oldChat=JSON.stringify(chat);
  const oldCurrentMap=currentMap;
  const oldUi=JSON.stringify([matchPhase,round,currentMap,initialMapIndex,mapPicks,scoreMapPicks,scores,bestFinish,tiePickTeam,raceTimes,s.status]);
  roomState=s;lastRemoteAt=Number(s.updatedAt||lastRemoteAt);
  players=Array.isArray(s.players)?s.players:[];spectators=Array.isArray(s.spectators)?s.spectators:[];scores=s.scores||{};round=Number(s.round||1);
  overtimeThreshold=Number(s.overtimeThreshold??6);
  chat=Array.isArray(s.chat)?s.chat:[];bestFinish=s.bestFinish||{A:null,B:null};raceTimes=s.raceTimes&&typeof s.raceTimes==="object"?s.raceTimes:{};
  mapPicks=Array.isArray(s.mapPicks)?s.mapPicks:[];scoreMapPicks=Array.isArray(s.scoreMapPicks)?s.scoreMapPicks:[];tiePickTeam=s.tiePickTeam||null;
  matchPhase=s.matchPhase||(s.status==="waiting"?"waiting":(mapPicks.length>=6?"initial_maps":"draft"));
  initialMapIndex=Number(s.initialMapIndex||0);currentMap=s.currentMap||null;
  mapPool=Array.isArray(s.mapPool)&&s.mapPool.length?s.mapPool:mapPool;
  mapStars=s.mapStars&&typeof s.mapStars==="object"?s.mapStars:Object.fromEntries(mapPool.map(m=>[m,3]));
  mapCovers=s.mapCovers&&typeof s.mapCovers==="object"?s.mapCovers:{};customMaps=Array.isArray(s.customMaps)?s.customMaps:[];officialPool=s.officialPool||"all";officialVersion=s.officialVersion??null;carModeEnabled=!!s.carModeEnabled;
  const meNow=players.find(p=>p.id===me.id);
  const meSpectator=spectators.find(p=>p.id===me.id);
  if(meNow){me.spectator=false;me.team=meNow.team;me.owner=!!meNow.owner;me.captain=!!meNow.captain;}
  else if(meSpectator){me.spectator=true;me.team=null;me.owner=false;me.captain=false;me.name=meSpectator.name||me.name;}
  else if(room){
    // A member removed by the server is an actual removal, not a transient polling failure.
    clearLocalRoom(true);toast("你已被移出房間");return;
  }
  if((s.status==="active"||s.status==="finished") && document.getElementById("room")?.classList.contains("active")) screen("match");
  if(s.status==="waiting" && document.getElementById("match")?.classList.contains("active")) screen("room");
  const playersChanged=oldPlayers!==JSON.stringify(players);
  const mapsChanged=oldMaps!==JSON.stringify([mapPool,mapStars]);
  const chatChanged=oldChat!==JSON.stringify(chat);
  const uiChanged=oldUi!==JSON.stringify([matchPhase,round,currentMap,initialMapIndex,mapPicks,scoreMapPicks,scores,bestFinish,tiePickTeam,raceTimes,s.status]);
  if(playersChanged||!lastPlayersSignature){renderRoom();lastPlayersSignature=JSON.stringify(players);}
  renderScores();
  if(mapsChanged||!lastMapSignature){renderMapLibrary();lastMapSignature=JSON.stringify([mapPool,mapStars]);}
  if(s.status==="active"||s.status==="finished"){
    $("roomStatus").textContent=s.status==="active"?"比賽進行中":"比賽已結束";
    if(s.status==="finished"){
      const winner=s.winner||null;
      $("roundState").textContent=winner?`${winner} 隊獲勝`:"平手";
      $("mapPickHint").textContent=`最終比分 A ${teamTotal("A")}：B ${teamTotal("B")}。${winner?winner+" 隊獲勝。":"總分與最快衝線紀錄相同。"}`;
    }
    const resultSig=JSON.stringify([currentMap,round,players.map(p=>[p.id,p.name,p.team]),raceTimes]);
    if(resultSig!==lastResultsSignature){if(s.status==="active"&&["initial_maps","score_map_active"].includes(matchPhase))buildResults(true);lastResultsSignature=resultSig;}
    if(uiChanged||mapsChanged)renderMapPicker();
    if(s.status==="finished"){
      const winner=s.winner||null;
      $("roundState").textContent=winner?`${winner} 隊獲勝`:"平手";
      $("mapPickHint").textContent=`最終比分 A ${teamTotal("A")}：B ${teamTotal("B")}。${winner?winner+" 隊獲勝。":"總分與最快衝線紀錄相同。"}`;
    }
    if(chatChanged||!lastChatSignature){renderChat();lastChatSignature=JSON.stringify(chat);}
  }
}
async function pushState(){if(!room||!me.token||syncing)return;syncing=true;try{const s=snapshot();await rpc("update_match_room",{p_code:room.code,p_token:me.token,p_state:s});roomState=s;lastRemoteAt=Number(s.updatedAt||Date.now())}catch(e){toast("同步失敗："+e.message)}finally{syncing=false}}
async function refreshRoom(){if(!room||!me.token||syncing||refreshing)return;refreshing=true;try{const s=await rpc("get_match_room",{p_code:room.code,p_token:me.token});if(s&&(!s.updatedAt||Number(s.updatedAt)>=lastRemoteAt)){applyState(s)}}catch(e){if(/無法存取此房間|你已不在此房間/.test(e.message)){clearLocalRoom(true);toast("你的房間連線已失效，請重新加入或確認是否被房主移出");}else{console.warn("房間同步暫時失敗，保留目前畫面：",e.message);const n=$("roomStatus");if(n)n.dataset.connection="暫時離線";}}finally{refreshing=false}}
function startPolling(){stopPolling();refreshRoom();pollHandle=setInterval(refreshRoom,3000)}
function stopPolling(){if(pollHandle){clearInterval(pollHandle);pollHandle=null}}
function isRoomOwner(){return !!players.find(p=>p.id===me.id)?.owner;}
function renderRoom(){
  if(!room)return;$("roomCode").textContent=room.code;$("playerCount").textContent=`${players.length} / 6${spectators.length?` · 觀眾 ${spectators.length}`:""}`;
  const owner=isRoomOwner();
  const renderTeam=t=>players.filter(p=>p.team===t).map(p=>`<div class="player">${esc(p.name)} ${p.captain?"★ 隊長":""} ${p.owner?"♛ 房主":""}${owner&&roomState?.status==="waiting"?` <button class="captainBtn" data-captain="${esc(p.id)}">${p.captain?"取消隊長":"指定隊長"}</button> <select class="teamAssign" data-team-player="${esc(p.id)}" aria-label="調整隊伍"><option value="A" ${p.team==="A"?"selected":""}>A 隊</option><option value="B" ${p.team==="B"?"selected":""}>B 隊</option></select>${p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}`:""}</div>`).join("")||'<small class="muted">尚無隊員</small>';
  $("teamAPlayers").innerHTML=renderTeam("A");$("teamBPlayers").innerHTML=renderTeam("B");
  const unassigned=players.filter(p=>!p.team),unassignedEl=$("unassignedPlayers");
  if(unassignedEl)unassignedEl.innerHTML=unassigned.map(p=>`<div class="player">${esc(p.name)} ${p.owner?"♛ 房主":""}${owner&&roomState?.status==="waiting"?` <select class="teamAssign" data-team-player="${esc(p.id)}"><option value="">指定隊伍…</option><option value="A">A 隊</option><option value="B">B 隊</option></select>${p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}`:""}</div>`).join("")||'<small class="muted">所有玩家都已分隊</small>';
  document.querySelectorAll("[data-captain]").forEach(b=>b.onclick=()=>setCaptain(b.dataset.captain));
  document.querySelectorAll("[data-team-player]").forEach(sel=>sel.onchange=()=>{if(sel.value)setPlayerTeam(sel.dataset.teamPlayer,sel.value)});
  document.querySelectorAll("[data-kick]").forEach(b=>b.onclick=()=>kickPlayer(b.dataset.kick));
  $("startMatch").style.display=owner?"":"none";
  const rsb=$("roomSettingsBtn");if(rsb)rsb.style.display=owner?"":"none";
  const spec=$("spectatorList");if(spec)spec.textContent=spectators.length?`觀眾席：${spectators.map(x=>x.name).join("、")}`:"目前沒有觀眾。";
  const smh=$("spectatorMatchHint");if(smh)smh.textContent=me.spectator?"你目前位於觀眾席，只能觀看比賽，不能輸入成績或隊伍聊天室。":"";
  const capA=players.find(p=>p.team==="A"&&p.captain),capB=players.find(p=>p.team==="B"&&p.captain);
  $("roomStatus").textContent=owner?`房主管理中。A 隊隊長：${capA?capA.name:"尚未指定"}；B 隊隊長：${capB?capB.name:"尚未指定"}。`:`等待房主指定隊長。A 隊：${capA?capA.name:"尚未指定"}；B 隊：${capB?capB.name:"尚未指定"}。`;
  $("joinA").disabled=roomState?.status!=="waiting";$("joinB").disabled=roomState?.status!=="waiting";$("startMatch").disabled=!owner||!capA||!capB;
}
function esc(s){return String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]))}
function saveRoomSession(){if(!room||!me.id||!me.token)return;localStorage.setItem("mr_room_code",room.code);localStorage.setItem("mr_session_"+room.code,JSON.stringify({id:me.id,token:me.token,name:me.name,mode:window.MRAuth?.signedIn?"account":"guest"}));}
function clearLocalRoom(clearSession=true){stopPolling();if(clearSession&&room){localStorage.removeItem("mr_session_"+room.code);localStorage.removeItem("mr_room_code");}room=null;roomState=null;players=[];scores={};chat=[];raceTimes={};lastPlayersSignature="";lastMapSignature="";lastChatSignature="";lastResultsSignature="";screen("home");}
async function resumeLastRoom(){await (window.MRAuth?.ready||Promise.resolve());const c=localStorage.getItem("mr_room_code");if(!c)return;try{const raw=localStorage.getItem("mr_session_"+c);if(!raw)return;const sess=JSON.parse(raw);const identity=(window.MRAuth?.signedIn||window.MRAuth?.guest)?window.MRAuth.identity(sess.name||"玩家"):{id:sess.id};if(identity?.mode==="account"&&identity.id!==sess.id){console.info("登入身分與上次房間不同，保留房間資料但不自動恢復");return;}const resumeId=identity?.mode==="guest"&&(sess.mode==="guest"||!sess.mode)?sess.id:(identity?.id||sess.id);me={id:resumeId,token:sess.token,name:sess.name||"玩家",team:null,owner:false,captain:false};room={code:c};const s=await rpc("get_match_room",{p_code:c,p_token:me.token});applyState(s);screen(s.status==="active"||s.status==="finished"?"match":"room");startPolling();toast("已恢復上次房間連線");}catch(e){console.warn("恢復房間失敗：",e.message);}}

async function create(){try{await (window.MRAuth?.ready||Promise.resolve());me.name=$("nickname").value.trim()||"玩家";const identity=window.MRAuth?.identity(me.name);if(!identity)throw Error("請先登入或選擇遊客模式");me.id=identity.id;me.token=newToken();me.owner=true;if(identity.mode==="guest")localStorage.setItem("mr_player_id",me.id);localStorage.setItem("mr_player_token",me.token);const c=code();room={code:c,owner:true};players=[{id:me.id,name:me.name,team:null,owner:true,captain:false}];round=1;scores={};spectators=[];chat=[];overtimeThreshold=6;bestFinish={A:null,B:null};raceTimes={};mapPicks=[];scoreMapPicks=[];tiePickTeam=null;matchPhase="waiting";initialMapIndex=0;currentMap=null;resultMapKey=null;mapPool=[...officialMapNames];mapStars=Object.fromEntries(officialMaps.map(x=>[x.name,x.stars]));mapCovers={};customMaps=[];officialPool=document.getElementById("createPool")?.value||"all";officialVersion=null;carModeEnabled=!!document.getElementById("createCarMode")?.checked;roomState={...snapshot(),status:"waiting"};try{await rpc("create_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_state:roomState,p_pool:officialPool})}catch(e){if(!/p_pool|function|schema cache/i.test(e.message))throw e;await rpc("create_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_state:roomState})}await refreshRoom().catch(()=>{});saveRoomSession();lastPlayersSignature="";lastMapSignature="";renderRoom();renderMapLibrary();$("roomStatus").textContent="等待玩家加入";screen("room");startPolling();toast("雲端房間已建立！代碼："+c)}catch(e){room=null;toast("建立失敗："+e.message)}}
async function join(){try{
  await (window.MRAuth?.ready||Promise.resolve());
  const c=$("roomCodeInput").value.trim().toUpperCase();if(c.length!==6)return toast("請輸入 6 位房間代碼");
  let sess=null;try{sess=JSON.parse(localStorage.getItem("mr_session_"+c)||"null")}catch{}
  me.name=$("nickname").value.trim()||sess?.name||"玩家";const identity=window.MRAuth?.identity(me.name);if(!identity)throw Error("請先登入或選擇遊客模式");const legacyGuestSession=identity.mode==="guest"&&sess&&(!sess.mode||sess.mode==="guest");me.id=legacyGuestSession?sess.id:identity.id;me.token=sess?.id===me.id?sess.token:newToken();me.spectator=false;
  const s=await rpc("join_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_name:me.name});
  room={code:c,owner:false};saveRoomSession();lastPlayersSignature="";lastMapSignature="";lastChatSignature="";lastResultsSignature="";applyState(s);screen(s.status==="active"||s.status==="finished"?"match":"room");startPolling();toast("已加入雲端房間");
}catch(e){toast("加入失敗："+e.message)}}
async function team(t){if(!room)return;if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊伍");if(players.length>=6)return toast("房間已滿");const p=players.find(x=>x.id===me.id);if(!p)return toast("找不到你的玩家資料");p.team=t;me.team=t;renderRoom();await pushState()}
async function setPlayerTeam(playerId,teamName){
  if(!isRoomOwner())return toast("只有房主可以調整其他玩家隊伍");
  if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊伍");
  try{const s=await rpc("set_match_player_team",{p_code:room.code,p_token:me.token,p_player_id:playerId,p_team:teamName});applyState(s);toast("已更新玩家隊伍");}
  catch(e){toast("調整隊伍失敗："+e.message);}
}
async function setCaptain(playerId){
  if(!isRoomOwner())return toast("只有房主可以指定隊長");
  if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊長");
  const target=players.find(p=>p.id===playerId);if(!target||!target.team)return toast("請先把玩家分配到 A 或 B 隊");
  try{const s=await rpc("set_match_captain",{p_code:room.code,p_token:me.token,p_player_id:playerId});applyState(s);toast(`${target.name} 已${target.captain?"取消":"獲指定為"}隊長`);}
  catch(e){toast("指定隊長失敗："+e.message);}
}
async function start(){
  if(!isRoomOwner())return toast("只有房主可以開始比賽");
  if(mapPool.length<6)return toast("選圖／Ban 流程至少需要 6 張不同地圖");
  if(!players.some(p=>p.team==="A")||!players.some(p=>p.team==="B"))return toast("A、B 隊都需要至少一位玩家");
  if(players.some(p=>!p.team))return toast("請先把所有玩家分配到 A 或 B 隊");
  if(!players.some(p=>p.team==="A"&&p.captain)||!players.some(p=>p.team==="B"&&p.captain))return toast("請先由房主各指定一位 A、B 隊隊長");
  roomState.status="active";matchPhase="draft";mapPicks=[];scoreMapPicks=[];tiePickTeam=null;raceTimes={};initialMapIndex=0;currentMap=null;resultMapKey=null;
  renderMapPicker();buildResults();renderScores();screen("match");await pushState();
}
function starLabel(n){return "★".repeat(Math.max(1,Math.min(7,Number(n)||3)));}
function sortedMaps(names=mapPool){return [...names].sort((a,b)=>(Number(mapStars[b])||3)-(Number(mapStars[a])||3)||mapPool.indexOf(a)-mapPool.indexOf(b));}

function renderRoomSettings(){
  const owner=isRoomOwner(); const mp=$("roomMapPanel"); if(mp)mp.style.display=owner?"":"none"; const rp=$("roomRulesPanel"); if(rp)rp.style.display=room?"":"none";
  const threshold=$("overtimeThreshold"); if(threshold) threshold.value=String(overtimeThreshold||6);
  const hint=$("roomSettingsHint"); if(hint) hint.textContent=owner?"只有房主可以修改本房間設定。修改後會同步給所有成員。":"只有房主可以修改本房間設定。";
}
async function saveRoomSettings(){
  if(!isRoomOwner())return toast("只有房主可以修改房間設定");
  const n=Math.floor(Number($("overtimeThreshold").value));
  if(!Number.isFinite(n)||n<0||n>99)return toast("加賽門檻請輸入 0～99 分");
  overtimeThreshold=n;renderRoomSettings();await pushState();toast(`已將加賽門檻設為 ${n} 分`);
}

function renderMapLibrary(){
  const list=$("mapLibraryList"); if(!list)return;
  const owner=!!players.find(p=>p.id===me.id)?.owner;
  const locked=mapPicks.length>0 || roomState?.status==="active";
  const groups=[7,6,5,4,3,2,1].map(stars=>({stars,names:sortedMaps().filter(m=>(Number(mapStars[m])||3)===stars)})).filter(g=>g.names.length);
  list.innerHTML=groups.map(g=>`<div class="map-tier"><div class="map-tier-title">${g.stars} 星賽道 <span>${starLabel(g.stars)}</span><small>${g.names.length} 張</small></div>${g.names.map(m=>`<div class="map-library-item"><span>${esc(m)}</span><span class="map-item-meta">${starLabel(mapStars[m])}${owner&&!locked&&mapPool.length>6?` <button class="map-remove" data-remove-map="${mapPool.indexOf(m)}" aria-label="移除地圖">移除</button>`:""}</span></div>`).join("")}</div>`).join("")||'<small class="muted">尚未加入地圖</small>';
  list.querySelectorAll("[data-remove-map]").forEach(b=>b.onclick=async()=>{if(mapPool.length<=6)return toast("至少保留 6 張不同地圖");const i=Number(b.dataset.removeMap);const removed=mapPool.splice(i,1)[0];delete mapStars[removed];delete mapCovers[removed];customMaps=customMaps.filter(m=>m!==removed);renderMapLibrary();await pushState();toast("已移除地圖")});
  const input=$("newMapName"),add=$("addMapName"),preset=$("mapPresetSelect"),load=$("loadMapPreset"),rating=$("newMapStars");
  if(input)input.disabled=!owner||locked;if(add)add.disabled=!owner||locked;if(preset)preset.disabled=!owner||locked;if(load)load.disabled=!owner||locked;if(rating)rating.disabled=!owner||locked;
  const hint=$("mapLibraryHint");if(hint)hint.textContent=locked?"選圖流程已開始，地圖清單已鎖定。":"只有房主可以編輯地圖清單；官方預設地圖依星級分組，選圖時會按星級由高至低排列。地圖清單會同步給所有玩家。";
}
async function addMapName(){
  if(!me.owner)return toast("只有房主可以管理地圖清單");
  if(mapPicks.length||roomState?.status==="active")return toast("比賽開始後不能修改地圖清單");
  const input=$("newMapName"),name=input.value.trim(),stars=Number($("newMapStars").value||3);
  if(!name)return toast("請先輸入地圖名稱");
  if(mapPool.some(m=>m.toLowerCase()===name.toLowerCase()))return toast("地圖清單已有這個名稱");
  if(name.length>40)return toast("地圖名稱最多 40 個字");
  mapPool.push(name);mapStars[name]=stars;if(!customMaps.includes(name))customMaps.push(name);input.value="";renderMapLibrary();await pushState();toast(`已加入 ${stars} 星地圖並同步`);
}
async function loadMapPreset(){
  if(!me.owner)return toast("只有房主可以管理地圖清單");
  if(mapPicks.length||roomState?.status==="active")return toast("比賽開始後不能更換地圖清單");
  const preset=$("mapPresetSelect").value;
  if(preset==="official"||preset==="league"){
    const keep=customMaps.filter(m=>mapPool.includes(m));
    try{const data=await rpc("get_official_pool",{p_pool:preset==="league"?"league":"all"});
      if(data&&Array.isArray(data.maps)&&data.maps.length){mapPool=data.maps.map(m=>m.name);mapStars=Object.fromEntries(data.maps.map(m=>[m.name,m.stars]));mapCovers=Object.fromEntries(data.maps.filter(m=>m.cover_url).map(m=>[m.name,m.cover_url]));officialPool=preset==="league"?"league":"all";officialVersion=data.version??null;}
      else throw Error("官方池尚無已發布地圖");
    }catch(e){if(preset==="league")return toast("聯賽圖池尚無已發布地圖："+e.message);mapPool=[...officialMapNames];mapStars=Object.fromEntries(officialMaps.map(x=>[x.name,x.stars]));mapCovers={};officialPool="all";}
    keep.forEach(m=>{if(!mapPool.includes(m)){mapPool.push(m);mapStars[m]=mapStars[m]||3}});
  }
  else if(preset==="demo"){mapPool=[...demoMapPreset];mapStars=Object.fromEntries(demoMapPreset.map(m=>[m,3]));}
  else return toast("目前保留自訂清單");
  renderMapLibrary();await pushState();toast(preset==="demo"?"已載入範例地圖清單":`已載入${preset==="league"?"聯賽圖":"全圖"}（${mapPool.length} 張，含保留自訂圖）`);
}
function trailingTeam(){
  const a=teamTotal("A"),b=teamTotal("B");if(a!==b)return a<b?"A":"B";
  const fa=bestFinish.A,fb=bestFinish.B;if(fa===null&&fb===null)return tiePickTeam;if(fa===null)return "A";if(fb===null)return "B";if(fa!==fb)return fa>fb?"A":"B";return tiePickTeam;
}
function renderMapPicker(){
  renderMapLibrary();const step=mapPicks.length,next=mapDraftOrder[step];
  const used=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map)];
  const select=$("mapSelect"),previous=select.value;
  select.innerHTML=[7,6,5,4,3,2,1].map(stars=>{const names=sortedMaps().filter(m=>(Number(mapStars[m])||3)===stars&&!used.includes(m));return names.length?`<optgroup label="${stars} 星賽道 ${starLabel(stars)}">${names.map(m=>`<option value="${esc(m)}">${esc(m)}</option>`).join("")}</optgroup>`:""}).join("");
  if([...select.options].some(o=>o.value===previous))select.value=previous;
  const mine=players.find(p=>p.id===me.id);let turn=null,canChoose=false,showSelect=false;
  if(matchPhase==="draft"){turn=next;canChoose=!!turn&&!!mine&&mine.team===turn.team&&!!mine.captain;showSelect=!!turn;}
  else if(matchPhase==="score_pick"){const t=trailingTeam();turn=t?{team:t,action:"pick",label:`${t} 隊（目前落後方）選圖`}:null;canChoose=!!t&&!!mine&&mine.team===t&&!!mine.captain;showSelect=!!t;}
  let title="",hint="",action="";
  if(matchPhase==="draft"){
    title=next?next.label:"開場選圖／Ban 已完成";
    hint=next?"開場階段：A 選王圖 → B 選王圖 → B Ban → A Ban → B Ban → A Ban。六步完成後，先跑完兩張王圖。":"六步驟完成。接下來依序跑完 A、B 兩隊選出的兩張王圖；兩張都跑完前，不會啟動落後方選圖。";
    action=next?(next.action==="pick"?"選擇王圖":"Ban 禁選地圖"):"開場流程完成";
  }else if(matchPhase==="initial_maps"){
    title=`開場王圖 ${initialMapIndex+1}／2`;hint=`目前地圖：${currentMap||"待同步"}。先完成這兩張王圖的比賽，之後才開始由落後方選圖。`;action="開場王圖進行中";
  }else if(matchPhase==="score_pick"){
    title=turn?turn.label:"比分及最快衝線紀錄完全相同";
    hint=turn?`目前比分 A ${teamTotal("A")}：B ${teamTotal("B")}。兩張王圖都完成後，才依目前累積總分由落後方隊長選下一張地圖。`:"兩隊總分相同，最快衝線紀錄也相同。請房主指定本次選圖隊伍。";
    action=turn?"落後方選擇下一張地圖":"等待房主決定選圖隊伍";
  }else if(matchPhase==="score_map_active"){
    title="本回合地圖已選定";hint=`目前地圖：${currentMap||"待同步"}。完成並提交成績後，系統會重新比較總分，再由當時落後方選下一張。`;action="地圖已鎖定";
  }else if(matchPhase==="finished"){title="比賽已結束";hint=`最終比分 A ${teamTotal("A")}：B ${teamTotal("B")}。${roomState?.winner?roomState.winner+" 隊獲勝。":"比賽已完成。"}`;action="流程完成";}
  else{title="等待開賽";hint="等待房主開始比賽。";action="尚未開始";}
  $("mapPickTeam").textContent=title;$("mapPickHint").textContent=hint;$("mapPickAction").textContent=action;
  select.style.display=showSelect?"":"none";$("mapSelectLabel").style.display=showSelect?"":"none";$("confirmMapPick").style.display=showSelect?"":"none";
  select.disabled=!canChoose||select.options.length===0;$("confirmMapPick").disabled=!canChoose||select.options.length===0;
  $("confirmMapPick").textContent=matchPhase==="score_pick"?"確認落後方選圖":(next?.action==="pick"?"確認選王圖":"確認 Ban 圖");
  const status=$("mapDraftStatus");status.innerHTML=mapDraftOrder.map((item,i)=>{const x=mapPicks[i];return `<div class="draftstep ${x?"done":""} ${matchPhase==="draft"&&i===step?"current":""}"><span>${i+1}. ${item.label}</span><b>${x?`${esc(x.map)}${x.action==="ban"?" · BAN":""}`:(matchPhase==="draft"&&i===step?"等待操作":"尚未輪到")}</b></div>`}).join("");
  if(matchPhase!=="draft")status.innerHTML+=`<div class="draftstep done"><span>開場王圖 1</span><b>${esc(mapPicks[0]?.map||"未選")}</b></div><div class="draftstep done"><span>開場王圖 2</span><b>${esc(mapPicks[1]?.map||"未選")}</b></div>`;
  scoreMapPicks.forEach((x,i)=>{status.innerHTML+=`<div class="draftstep done"><span>落後方選圖 ${i+1}（${x.team} 隊）</span><b>${esc(x.map)}</b></div>`;});
  const tieControls=$("tieBreakControls");if(tieControls)tieControls.style.display=matchPhase==="score_pick"&&!turn&&isRoomOwner()?"":"none";
  const prompt=$("captainPrompt");if(canChoose){prompt.className="captain-prompt active";prompt.textContent=`隊長提醒：${title}，請從下拉選單操作。提示不會鎖定聊天室或切換畫面。`;}
  else if(matchPhase==="draft"&&next){prompt.className="captain-prompt";prompt.textContent=`目前等待 ${next.label}；聊天室可照常使用。`;}
  else if(matchPhase==="score_pick"){prompt.className="captain-prompt";prompt.textContent=turn?`目前由 ${turn.team} 隊隊長選圖；聊天室可照常使用。`:"總分與最快紀錄皆相同，等待房主指定選圖隊伍；聊天室可照常使用。";}
  else{prompt.className="captain-prompt";prompt.textContent="目前階段不需要隊長操作地圖；聊天室可照常使用。";}
  window.currentMapDraftStep=step;window.currentMapDraftTurn=turn;
  const racing=matchPhase==="initial_maps"||matchPhase==="score_map_active";
  $("resultInputs").style.display=racing?"":"none";$("submitResults").style.display=racing&&!me.spectator?"":"none";$("submitResults").disabled=!parseTime(document.querySelector("[data-my-time]")?.value||"");$("submitResults").textContent=raceTimes[me.id]!==undefined?"更新我的成績":"提交我的成績";
  if(racing)$("matchRound").textContent=round<=7?`第 ${round} 回合 · ${currentMap||"地圖待定"}`:`加時第 ${round-7} 回合 · ${currentMap||"地圖待定"}`;
}
function buildResults(preserve=true){ if(window.MRCentral)window.MRCentral.onRender();
  const mine=players.find(p=>p.id===me.id);
  const previous=preserve&&resultMapKey===currentMap?document.querySelector('[data-my-time]')?.value||"":"";
  resultMapKey=currentMap;
  $("matchRound").textContent=`${round<=7?`第 ${round} 回合`:`加時第 ${round-7} 回合`} · ${currentMap||"地圖待定"}`;
  const rows=players.map(p=>{
    const submitted=raceTimes[p.id];
    const isMine=p.id===me.id;
    const status=submitted!==undefined?`已提交：${formatTime(submitted)}`:"尚未提交";
    return `<div class="resultrow"><label>${esc(p.name)} (${p.team||"未分隊"})<small class="muted">${status}</small>${isMine?`<input data-my-time type="text" inputmode="text" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="分:秒:毫秒，例如 01:23:456" value="${submitted!==undefined?formatTime(submitted):esc(previous)}">`:""}</label></div>`;
  }).join("");
  $("resultInputs").innerHTML=rows;
  const count=Object.keys(raceTimes).length;$("roundState").textContent=`已提交 ${count}/${players.length} 人`;
  const input=document.querySelector('[data-my-time]');
  if(input)input.addEventListener("input",()=>{ $("submitResults").disabled=!parseTime(input.value); });
  $("submitResults").disabled=!input||!parseTime(input.value);
  $("submitResults").textContent=raceTimes[me.id]!==undefined?"更新我的成績":"提交我的成績";
}
function parseTime(s){let normalized=String(s||"").trim().replace(/[：；;]/g,":");let m=normalized.match(/^(\d{1,2}):([0-5]?\d):(\d{1,3})$/);if(!m)return null;return (+m[1])*60000+(+m[2])*1000+(+(m[3].padStart(3,"0")))}
function formatTime(ms){ms=Number(ms)||0;const min=Math.floor(ms/60000),sec=Math.floor(ms%60000/1000),milli=ms%1000;return `${String(min).padStart(2,"0")}:${String(sec).padStart(2,"0")}:${String(milli).padStart(3,"0")}`}
async function submit(){
  if(!room)return toast("尚未加入房間");
  if(!["initial_maps","score_map_active"].includes(matchPhase))return toast("目前不是可提交成績的比賽階段");
  const input=document.querySelector('[data-my-time]'),timeMs=parseTime(input?.value||"");
  if(timeMs===null)return toast("請輸入有效時間，格式：分:秒:毫秒");
  $("submitResults").disabled=true;
  try{
    const s=await rpc("submit_match_result",{p_code:room.code,p_token:me.token,p_time_ms:timeMs});
    applyState(s);
    if(s.raceTimes&&Object.keys(s.raceTimes).length)toast("成績已提交／更新，等待其他玩家輸入");
    else if(s.status==="finished")toast("本場比賽已結束");
    else toast("所有玩家成績已收齊，分數已自動計算");
    renderMapPicker();renderScores();
  }catch(e){$("submitResults").disabled=false;toast("提交成績失敗："+e.message);}
}
function finishMatch(){const a=teamTotal("A"),b=teamTotal("B"),result=a>b?"A":b>a?"B":(bestFinish.A===null&&bestFinish.B===null?null:(bestFinish.A===null?"B":bestFinish.B===null?"A":bestFinish.A<bestFinish.B?"A":bestFinish.B<bestFinish.A?"B":null));roomState.status="finished";matchPhase="finished";$("roundState").textContent=result?`${result} 隊獲勝`:"平手";toast(result?`${result} 隊獲勝！`:"總分相同且最快時間也相同，請房主確認");$("matchRound").textContent="比賽結束";$("mapPickHint").textContent=`最終比分 A ${a}：B ${b}。${result?result+" 隊獲勝。":"無法依最快衝線分出勝負。"}`;}

async function exitMatch(){
  if(!room)return;
  if(!window.confirm("確定要退出這場比賽／房間嗎？\n退出後可用相同房間代碼重新加入；已提交的成績與累積分數會保留。"))return;
  const btn=$("exitMatch")||$("leaveRoom");if(btn)btn.disabled=true;
  stopPolling();
  try{
    await rpc("leave_match_room",{p_code:room.code,p_token:me.token});
    const codeNow=room.code;
    // 保留此房間的本機身分憑證，讓重新加入時沿用相同 player_id，恢復原隊伍及成績。
    localStorage.removeItem("mr_room_code");
    clearLocalRoom(false);
    toast("已退出比賽；重新輸入房間代碼即可恢復原身分與成績");
  }catch(e){toast("退出失敗："+e.message+"；仍保留在房間");startPolling();}
  finally{if(btn)btn.disabled=false;}
}
async function kickPlayer(playerId){
  if(!isRoomOwner())return toast("只有房主可以踢出玩家");
  const target=players.find(p=>p.id===playerId);if(!target)return;
  if(playerId===me.id)return toast("房主不能踢出自己，請使用退出比賽");
  if(!window.confirm(`確定要將「${target.name}」踢出房間嗎？\n被踢出的玩家將無法使用原身分重新加入。`))return;
  try{const s=await rpc("kick_match_player",{p_code:room.code,p_token:me.token,p_player_id:playerId});applyState(s);toast(`已將 ${target.name} 踢出房間`);}
  catch(e){toast("踢出失敗："+e.message);}
}
function allScorePlayers(){return [...players,...(Array.isArray(roomState?.departedPlayers)?roomState.departedPlayers:[])];}
function teamTotal(t){return allScorePlayers().filter(p=>p.team===t).reduce((n,p)=>n+(scores[p.id]||0),0)}
function renderScores(){$("scoreA").textContent=teamTotal("A");$("scoreB").textContent=teamTotal("B");const owner=isRoomOwner();const activeIds=new Set(players.map(p=>p.id));$("scoreTable").innerHTML=allScorePlayers().map(p=>`<div class="scoreline"><span>${esc(p.name)} · ${p.team||"未分隊"}${activeIds.has(p.id)?"":"（暫離）"}</span><span><b>${scores[p.id]||0} 分</b>${owner&&activeIds.has(p.id)&&p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}</span></div>`).join("");document.querySelectorAll("#scoreTable [data-kick]").forEach(b=>b.onclick=()=>kickPlayer(b.dataset.kick));}
$("createRoom").onclick=create;$("joinRoom").onclick=join;$("joinA").onclick=()=>team("A");$("joinB").onclick=()=>team("B");$("startMatch").onclick=start;$("submitResults").onclick=submit;$("confirmMapPick").onclick=async()=>{
  const mine=players.find(p=>p.id===me.id),chosen=$("mapSelect").value;if(!mine||!chosen)return toast("請選擇有效地圖");
  if(matchPhase==="draft"){
    const step=mapPicks.length,next=mapDraftOrder[step];if(!next||step>=mapDraftOrder.length)return toast("開場選圖／Ban 流程已完成");
    if(mine.team!==next.team||!mine.captain)return toast("目前不是你隊伍的操作回合");
    if(!mapPool.includes(chosen)||[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map)].includes(chosen))return toast("請選擇尚未使用的有效地圖");
    mapPicks.push({round:step+1,team:next.team,action:next.action,map:chosen,playerId:me.id,at:Date.now(),stage:"opening"});
    if(mapPicks.length===6){matchPhase="initial_maps";initialMapIndex=0;currentMap=mapPicks[0].map;buildResults(false);}
    renderMapPicker();renderChat();
    if(matchPhase==="initial_maps")toast(`開場王圖 1／2：${currentMap}，請開始比賽並輸入成績`);else toast(`${next.label}：${chosen}`);
    await pushState();
  }else if(matchPhase==="score_pick"){
    const teamName=trailingTeam();if(!teamName)return toast("目前總分與最快衝線紀錄相同，請等待房主指定選圖隊伍");if(mine.team!==teamName||!mine.captain)return toast(`目前由 ${teamName} 隊隊長選圖`);
    if(!mapPool.includes(chosen)||[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map)].includes(chosen))return toast("請選擇尚未使用或 Ban 的地圖");
    scoreMapPicks.push({round,team:teamName,action:"pick",map:chosen,playerId:me.id,at:Date.now()});matchPhase="score_map_active";currentMap=chosen;
    renderMapPicker();buildResults(false);toast(`${teamName} 隊（落後方）選擇：${chosen}`);await pushState();
  }
};
$("confirmTieBreak").onclick=async()=>{
  if(!isRoomOwner()||matchPhase!=="score_pick")return toast("只有房主能在完全平手時指定選圖隊伍");
  const a=teamTotal("A"),b=teamTotal("B");
  if(a!==b||bestFinish.A!==bestFinish.B)return toast("目前並非總分與最快衝線紀錄都相同");
  tiePickTeam=$("tieBreakTeam").value;
  renderMapPicker();await pushState();toast(`已指定 ${tiePickTeam} 隊隊長選圖`);
};
$("leaveRoom").onclick=exitMatch;$("exitMatch").onclick=exitMatch;
$("copyCode").onclick=()=>{if(navigator.clipboard)navigator.clipboard.writeText(room.code).then(()=>toast("已複製房間代碼")).catch(()=>toast(room.code));else toast(room.code)};
$("settingsBtn").onclick=()=>{renderRoomSettings();screen("settings")};
$("roomSettingsBtn")?.addEventListener("click",()=>{if(!isRoomOwner())return toast("只有房主可以開啟房間設定");renderRoomSettings();screen("settings")});$("settingsBack").onclick=()=>screen(room?(roomState?.status==="active"||roomState?.status==="finished"?"match":"room"):"home");
$("saveConfig").onclick=()=>{const u=$("supabaseUrl").value.trim().replace(/\/rest\/v1\/?$/i,"").replace(/\/$/,"");localStorage.setItem("mr_url",u);localStorage.setItem("mr_key",$("supabaseKey").value.trim());$("supabaseUrl").value=u;$("configStatus").textContent="設定已儲存。";toast("已儲存連線設定")};
$("supabaseUrl").value=localStorage.getItem("mr_url")||DEFAULT_URL;$("supabaseKey").value=localStorage.getItem("mr_key")||DEFAULT_KEY;
$("redeemAdmin").onclick=redeemAdmin;
$("saveRoomSettings")?.addEventListener("click",saveRoomSettings);
$("addMapName").onclick=addMapName;
$("loadMapPreset").onclick=loadMapPreset;
async function redeemAdmin(){
  if(!room||!me.token){$("adminStatus").textContent="請先加入要接管的房間，再兌換房主權限。";return toast("請先加入房間")}
  const password=$("adminPassword").value;
  if(!password){$("adminStatus").textContent="請輸入共用管理密碼。";return toast("請輸入管理密碼")}
  const btn=$("redeemAdmin");btn.disabled=true;
  try{
    const s=await rpc("redeem_matchroom_admin",{p_code:room.code,p_token:me.token,p_password:password});
    applyState(s);$("adminPassword").value="";
    $("adminStatus").textContent="兌換成功：你現在是此房間房主。原房主已降為一般玩家。";
    toast("房主權限接管成功");
  }catch(e){$("adminStatus").textContent=e.message||"兌換失敗，請確認密碼及房間狀態。";toast("兌換失敗："+e.message)}
  finally{btn.disabled=false}
}
document.querySelectorAll(".chat-tabs button").forEach(b=>b.onclick=()=>{chatTeam=b.dataset.team;document.querySelectorAll(".chat-tabs button").forEach(x=>x.classList.toggle("active",x===b));renderChat()});
function renderChat(){$("chatMessages").innerHTML=chat.filter(x=>x.team===chatTeam).map(x=>`<div class="chatmsg"><b>${esc(x.name)}：</b>${esc(x.text)}</div>`).join("")||'<span class="muted">尚無訊息</span>'}
$("sendChat").onclick=async()=>{if(me.spectator||!me.team)return toast("觀眾不能發送隊伍聊天室訊息");let v=$("chatInput").value.trim();if(!v)return;chat.push({team:chatTeam,name:me.name,text:v,at:Date.now()});$("chatInput").value="";renderChat();await pushState()};
const notice=$("connectionNotice");if(notice)notice.textContent="Supabase 雲端連線已預設；建立房間後可分享 6 位代碼給其他裝置。";
resumeLastRoom();
