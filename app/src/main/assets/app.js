const $=id=>document.getElementById(id);
const DEFAULT_URL="https://kmblmmwcdqckolgxksyv.supabase.co";
const DEFAULT_KEY="sb_publishable_YNewY1g0fki6-5Ha-N70aQ_1xLG9jg1";
let me={name:"玩家",team:null,id:null,spectator:false},room=null,round=1,players=[],spectators=[],scores={},chatTeam="A",chat=[],bestFinish={A:null,B:null},mapPicks=[],raceTimes=[];
let overtimeThreshold=6;
let roomState=null, pollHandle=null, syncing=false, refreshing=false, lastRemoteAt=0;
let lastPlayersSignature="", lastMapSignature="", lastChatSignature="", lastResultsSignature="";
let mapCovers={},customMaps=[],officialPool="all",officialVersion=null,carModeEnabled=false,timeTrialEnabled=false,timeTrial=null;
let matchPhase="waiting", initialMapIndex=0, currentMap=null, scoreMapPicks=[], tiePickTeam=null, resultMapKey=null;
let templateMode=null,wheelState=null,templateWinnerId=null;
let teamCount=2,totalRounds=7,roundHistory=[],nextPickTeam=null,lastRoundTeamPoints={A:0,B:0,C:0},chatScope="all";
/* 賽制模式只新增兩個：solo 單挑搶七／asia 亞洲盃（四人王圖加分在亞洲盃內）。
   全速對決不是獨立模式，是一般搶七加賽的選圖方式（overtime_pick）。 */
let matchMode="standard",modeBonus={A:0,B:0},modeWins={A:0,B:0},modeState=null;
const MATCH_MODES={standard:"一般模式",solo:"單挑 · 搶七",asia:"亞洲盃"};
function modeLabel(){return MATCH_MODES[matchMode]||MATCH_MODES.standard}
function modeTeamSize(){return matchMode==="solo"?1:0}
function overtimePicks(){return scoreMapPicks.filter(x=>x.overtime)}
function hardMapsLeft(used){return mapPool.some(m=>!used.includes(m)&&(Number(mapStars[m])||3)>=5)}
function asiaActiveIds(){return modeState&&Array.isArray(modeState.activeIds)&&modeState.activeIds.length?modeState.activeIds:players.map(p=>p.id)}
function playerName(id){return (players.find(p=>p.id===id)||{}).name||"玩家"}
function draftLength(){return 6}
function teamList(){return teamCount>=3?["A","B","C"]:["A","B"]}
function mapLabel(m){return window.MRI18n?MRI18n.mapName(m):m}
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
/* 1.2.8 開場 draft 順序動態產生：
   一般房間 ABBABA；計時挑戰房間由勝隊先選，順序 ABABAB（勝隊=A 流程）。
   每隊第一次 Ban 限五星以上、第二次 Ban 限五星以下（不含五星）。 */
function banStep(team,range){return {team,action:"ban",banRange:range,label:`${team} 隊 Ban 圖（${range==="high"?"五星以上":"五星以下"}）`}}
function draftOrder(){
  if(timeTrialEnabled&&timeTrial&&timeTrial.winnerTeam){
    const w=timeTrial.winnerTeam,l=w==="A"?"B":"A";
    return [{team:w,action:"pick",label:`${w} 隊選圖`},{team:l,action:"pick",label:`${l} 隊選圖`},
      banStep(w,"high"),banStep(l,"high"),banStep(w,"low"),banStep(l,"low")];
  }
  return [{team:"A",action:"pick",label:"A 隊選圖"},{team:"B",action:"pick",label:"B 隊選圖"},
    banStep("B","high"),banStep("A","high"),banStep("B","low"),banStep("A","low")];
}
function banRangeOk(step,map,used){
  if(!step||step.action!=="ban")return true;
  const inRange=m=>step.banRange==="high"?(Number(mapStars[m])||3)>=5:(Number(mapStars[m])||3)<5;
  if(inRange(map))return true;
  /* 該星級區間已無未用圖時放寬，避免卡死流程 */
  return !mapPool.some(m=>!used.includes(m)&&inRange(m));
}
function banRangeRelaxed(step,used){
  if(!step||step.action!=="ban")return false;
  const inRange=m=>step.banRange==="high"?(Number(mapStars[m])||3)>=5:(Number(mapStars[m])||3)<5;
  return !mapPool.some(m=>!used.includes(m)&&inRange(m));
}
let lastMapPromptKey="";
function toast(s){const t=$("toast");t.textContent=s;t.classList.add("show");setTimeout(()=>t.classList.remove("show"),2100)}
function screen(id){document.querySelectorAll(".screen").forEach(x=>x.classList.remove("active"));$(id).classList.add("active")}
function code(){return Math.random().toString(36).slice(2,8).toUpperCase()}
function newId(){return (crypto.randomUUID?crypto.randomUUID():"mr-"+Date.now()+Math.random().toString(36).slice(2))}
function newToken(){const a=new Uint8Array(32);crypto.getRandomValues(a);return Array.from(a,x=>x.toString(16).padStart(2,"0")).join("")}
function apiBase(){return ($("supabaseUrl").value.trim()||localStorage.getItem("mr_url")||DEFAULT_URL).replace(/\/+$/," ").trim().replace(/\/rest\/v1$/i,"")}
function apiKey(){return $("supabaseKey").value.trim()||localStorage.getItem("mr_key")||DEFAULT_KEY}
async function rpc(name,args){await (window.MRAuth?.ready||Promise.resolve());const base=apiBase(),key=apiKey();if(!base||!key)throw Error("連線設定不完整，請重新開啟 App");const bearer=(await window.MRAuth?.getAccessToken?.())||window.MRAuth?.accessToken||key;const r=await fetch(base+"/rest/v1/rpc/"+name,{method:"POST",headers:{"apikey":key,"Authorization":"Bearer "+bearer,"Content-Type":"application/json"},body:JSON.stringify(args)});let body;const _t=await r.text();try{body=_t?JSON.parse(_t):null}catch{body={message:_t}}if(!r.ok)throw Error(body.message||body.error_description||"連線中斷，請重試（"+r.status+"）");return body}
function snapshot(){return {players,spectators,scores,round,chat,bestFinish,mapPicks,scoreMapPicks,tiePickTeam,mapPool,mapStars,raceTimes,overtimeThreshold,mapCovers,customMaps,officialPool,officialVersion,carModeEnabled,timeTrialEnabled,timeTrial,status:roomState?.status||"waiting",matchPhase,initialMapIndex,currentMap,teamCount,totalRounds,nextPickTeam,templateMode,wheelState,templateWinnerId,matchMode,modeBonus,modeWins,modeState,updatedAt:Date.now()}}
function applyState(s){
  if(!s)return;
  const oldPlayers=JSON.stringify(players),oldMaps=JSON.stringify([mapPool,mapStars]),oldChat=JSON.stringify(chat);
  const oldCurrentMap=currentMap;
  const oldUi=JSON.stringify([matchPhase,round,currentMap,initialMapIndex,mapPicks,scoreMapPicks,scores,bestFinish,tiePickTeam,raceTimes,timeTrialEnabled,timeTrial,s.status]);
  roomState=s;lastRemoteAt=Number(s.updatedAt||lastRemoteAt);
  players=Array.isArray(s.players)?s.players:[];spectators=Array.isArray(s.spectators)?s.spectators:[];scores=s.scores||{};round=Number(s.round||1);
  overtimeThreshold=Number(s.overtimeThreshold??6);
  {const remoteChat=Array.isArray(s.chat)?s.chat:[];const key=x=>[x.playerId||x.name,x.at,x.text].join("|");const seen=new Set(remoteChat.map(key));const localOnly=chat.filter(x=>x.playerId===me.id&&!seen.has(key(x)));chat=[...remoteChat,...localOnly].sort((a,b)=>(a.at||0)-(b.at||0)).slice(-200);}bestFinish=s.bestFinish||{A:null,B:null,C:null};raceTimes=s.raceTimes&&typeof s.raceTimes==="object"?s.raceTimes:{};
  mapPicks=Array.isArray(s.mapPicks)?s.mapPicks:[];scoreMapPicks=Array.isArray(s.scoreMapPicks)?s.scoreMapPicks:[];tiePickTeam=s.tiePickTeam||null;
  matchPhase=s.matchPhase||(s.status==="waiting"?"waiting":(mapPicks.length>=6?"initial_maps":"draft"));
  initialMapIndex=Number(s.initialMapIndex||0);currentMap=s.currentMap||null;
  templateMode=s.templateMode||null;wheelState=s.wheelState||null;templateWinnerId=s.templateWinnerId||null;
  matchMode=MATCH_MODES[s.matchMode]?s.matchMode:"standard";modeBonus=s.modeBonus&&typeof s.modeBonus==="object"?{A:Number(s.modeBonus.A)||0,B:Number(s.modeBonus.B)||0}:{A:0,B:0};modeWins=s.modeWins&&typeof s.modeWins==="object"?{A:Number(s.modeWins.A)||0,B:Number(s.modeWins.B)||0}:{A:0,B:0};modeState=s.modeState&&typeof s.modeState==="object"?s.modeState:null;modeState=s.modeState&&typeof s.modeState==="object"?s.modeState:null;
  teamCount=Number(s.teamCount)>=3?3:2;totalRounds=Math.max(1,Math.min(15,Number(s.totalRounds||7)));
  roundHistory=Array.isArray(s.roundHistory)?s.roundHistory:[];nextPickTeam=s.nextPickTeam||null;
  lastRoundTeamPoints=s.lastRoundTeamPoints||{A:0,B:0,C:0};
  mapPool=Array.isArray(s.mapPool)&&s.mapPool.length?s.mapPool:mapPool;
  mapStars=s.mapStars&&typeof s.mapStars==="object"?s.mapStars:Object.fromEntries(mapPool.map(m=>[m,3]));
  mapCovers=s.mapCovers&&typeof s.mapCovers==="object"?s.mapCovers:{};customMaps=Array.isArray(s.customMaps)?s.customMaps:[];officialPool=s.officialPool||"all";officialVersion=s.officialVersion??null;carModeEnabled=!!s.carModeEnabled;timeTrialEnabled=!!s.timeTrialEnabled;timeTrial=s.timeTrial&&typeof s.timeTrial==="object"?s.timeTrial:null;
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
  const uiChanged=oldUi!==JSON.stringify([matchPhase,round,currentMap,initialMapIndex,mapPicks,scoreMapPicks,scores,bestFinish,tiePickTeam,raceTimes,timeTrialEnabled,timeTrial,s.status]);
  if(playersChanged||!lastPlayersSignature){renderRoom();lastPlayersSignature=JSON.stringify(players);}
  renderScores();
  if(mapsChanged||!lastMapSignature){renderMapLibrary();lastMapSignature=JSON.stringify([mapPool,mapStars]);}
  if(chatChanged||!lastChatSignature){renderChat();lastChatSignature=JSON.stringify(chat);}
  if(window.MRFeatures)MRFeatures.onState(s);if(window.MRTemplates)MRTemplates.onState(s);
  if(s.status==="active"||s.status==="finished"){
    $("roomStatus").textContent=s.status==="active"?"比賽進行中":"比賽已結束";
    if(s.status==="finished"){
      const winner=s.winner||null;
      $("roundState").textContent=winner?`${winner} 隊獲勝`:"平手";
      $("mapPickHint").textContent=`最終比分 ${teamList().map(x=>x+" "+teamTotal(x)).join("：")}。${winner?winner+" 隊獲勝。":"總分與最快衝線紀錄相同。"}`;
    }
    const resultSig=JSON.stringify([currentMap,round,players.map(p=>[p.id,p.name,p.team]),raceTimes]);
    if(resultSig!==lastResultsSignature){if(s.status==="active"&&["initial_maps","score_map_active","three_map_active","template_active","asia_map_active"].includes(matchPhase))buildResults(true);if(s.status==="active"&&matchPhase==="time_trial")renderTimeTrial();lastResultsSignature=resultSig;}
    if(uiChanged||mapsChanged)renderMapPicker();
    if(s.status==="finished"){
      const winner=s.winner||null;
      $("roundState").textContent=winner?`${winner} 隊獲勝`:"平手";
      $("mapPickHint").textContent=`最終比分 ${teamList().map(x=>x+" "+teamTotal(x)).join("：")}。${winner?winner+" 隊獲勝。":"總分與最快衝線紀錄相同。"}`;
    }
    if(chatChanged||!lastChatSignature){renderChat();lastChatSignature=JSON.stringify(chat);}
  }
}
let pushQueued=false;
async function pushState(){if(!room||!me.token)return;if(syncing){pushQueued=true;return;}syncing=true;try{do{pushQueued=false;const s=snapshot();await rpc("update_match_room",{p_code:room.code,p_token:me.token,p_state:s});roomState=s;lastRemoteAt=Number(s.updatedAt||Date.now())}while(pushQueued)}catch(e){toast("同步失敗："+e.message)}finally{syncing=false}}
async function refreshRoom(){if(!room||!me.token||syncing||refreshing||document.hidden)return;refreshing=true;try{const s=await rpc("get_match_room",{p_code:room.code,p_token:me.token});if(s)applyState(s)}catch(e){if(/無法存取此房間|你已不在此房間/.test(e.message)){clearLocalRoom(true);toast("你的房間連線已失效，請重新加入或確認是否被房主移出");}else{console.warn("房間同步暫時失敗，保留目前畫面：",e.message);const n=$("roomStatus");if(n)n.dataset.connection="暫時離線";}}finally{refreshing=false}}
function startPolling(){stopPolling();refreshRoom();pollHandle=setInterval(refreshRoom,1500)}
document.addEventListener("visibilitychange",()=>{if(document.visibilityState==="visible")refreshRoom()});
window.addEventListener("focus",()=>refreshRoom());
function stopPolling(){if(pollHandle){clearInterval(pollHandle);pollHandle=null}}
function isRoomOwner(){return !!players.find(p=>p.id===me.id)?.owner;}
function renderRoom(){
  if(!room)return;$("roomCode").textContent=room.code; $("playerCount").textContent=`${players.length} / ${teamCount>=3?9:6}${spectators.length?` · 觀眾 ${spectators.length}`:""}`;
  const owner=isRoomOwner();
  const renderTeam=t=>players.filter(p=>p.team===t).map(p=>`<div class="player">${esc(p.name)} ${p.captain?"★ 隊長":""} ${p.owner?"♛ 房主":""}${owner&&roomState?.status==="waiting"?` <button class="captainBtn" data-captain="${esc(p.id)}">${p.captain?"取消隊長":"指定隊長"}</button> <select class="teamAssign" data-team-player="${esc(p.id)}" aria-label="調整隊伍"><option value="A" ${p.team==="A"?"selected":""}>A 隊</option><option value="B" ${p.team==="B"?"selected":""}>B 隊</option>${teamCount>=3?`<option value="C" ${p.team==="C"?"selected":""}>C 隊</option>`:""}</select>${p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}`:""}</div>`).join("")||'<small class="muted">尚無隊員</small>';
  $("teamAPlayers").innerHTML=renderTeam("A");$("teamBPlayers").innerHTML=renderTeam("B");
  if($("teamCPlayers"))$("teamCPlayers").innerHTML=renderTeam("C");
  if($("teamCBox"))$("teamCBox").style.display=teamCount>=3?"":"none";
  if($("addTeamBtn"))$("addTeamBtn").style.display=teamCount>=3||!owner||roomState?.status!=="waiting"?"none":"";
  if($("threeTeamHint"))$("threeTeamHint").style.display=teamCount>=3?"":"none";
  const unassigned=players.filter(p=>!p.team),unassignedEl=$("unassignedPlayers");
  if(unassignedEl)unassignedEl.innerHTML=unassigned.map(p=>`<div class="player">${esc(p.name)} ${p.owner?"♛ 房主":""}${owner&&roomState?.status==="waiting"?` <select class="teamAssign" data-team-player="${esc(p.id)}"><option value="">指定隊伍…</option><option value="A">A 隊</option><option value="B">B 隊</option>${teamCount>=3?'<option value="C">C 隊</option>':""}</select>${p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}`:""}</div>`).join("")||'<small class="muted">所有玩家都已分隊</small>';
  document.querySelectorAll("[data-captain]").forEach(b=>b.onclick=()=>setCaptain(b.dataset.captain));
  document.querySelectorAll("[data-team-player]").forEach(sel=>sel.onchange=()=>{if(sel.value)setPlayerTeam(sel.dataset.teamPlayer,sel.value)});
  document.querySelectorAll("[data-kick]").forEach(b=>b.onclick=()=>kickPlayer(b.dataset.kick));
  $("startMatch").style.display=owner?"":"none";
  const rsb=$("roomSettingsBtn");if(rsb)rsb.style.display=owner?"":"none";
  const spec=$("spectatorList");if(spec)spec.textContent=spectators.length?`觀眾席：${spectators.map(x=>x.name).join("、")}`:"目前沒有觀眾。";
  const smh=$("spectatorMatchHint");if(smh)smh.textContent=me.spectator?"你目前位於觀眾席，只能觀看比賽，不能輸入成績或隊伍聊天室。":"";
  const caps=teamList().map(x=>players.find(p=>p.team===x&&p.captain));
  $("roomStatus").textContent=(owner?"房主管理中。":"等待房主指定隊長。")+teamList().map((x,i)=>`${x} 隊隊長：${caps[i]?caps[i].name:"尚未指定"}`).join("；")+"。";
  $("joinA").disabled=roomState?.status!=="waiting";$("joinB").disabled=roomState?.status!=="waiting";
  if($("joinC"))$("joinC").disabled=roomState?.status!=="waiting";
  $("startMatch").disabled=!owner||caps.some(c=>!c);
}
function esc(s){return String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]))}
function saveRoomSession(){if(!room||!me.id||!me.token)return;localStorage.setItem("mr_room_code",room.code);localStorage.setItem("mr_session_"+room.code,JSON.stringify({id:me.id,token:me.token,name:me.name,mode:window.MRAuth?.signedIn?"account":"guest"}));}
function clearLocalRoom(clearSession=true){stopPolling();if(clearSession&&room){localStorage.removeItem("mr_session_"+room.code);localStorage.removeItem("mr_room_code");}room=null;roomState=null;players=[];scores={};chat=[];raceTimes={};lastPlayersSignature="";lastMapSignature="";lastChatSignature="";lastResultsSignature="";screen("home");}
async function resumeLastRoom(){await (window.MRAuth?.ready||Promise.resolve());const c=localStorage.getItem("mr_room_code");if(!c)return;try{const raw=localStorage.getItem("mr_session_"+c);if(!raw)return;const sess=JSON.parse(raw);const identity=(window.MRAuth?.signedIn||window.MRAuth?.guest)?window.MRAuth.identity(sess.name||"玩家"):{id:sess.id};if(identity?.mode==="account"&&identity.id!==sess.id){console.info("登入身分與上次房間不同，保留房間資料但不自動恢復");return;}const resumeId=identity?.mode==="guest"&&(sess.mode==="guest"||!sess.mode)?sess.id:(identity?.id||sess.id);me={id:resumeId,token:sess.token,name:sess.name||"玩家",team:null,owner:false,captain:false};room={code:c};const s=await rpc("get_match_room",{p_code:c,p_token:me.token});applyState(s);screen(s.status==="active"||s.status==="finished"?"match":"room");startPolling();toast("已恢復上次房間連線");}catch(e){console.warn("恢復房間失敗：",e.message);}}

async function create(){try{await (window.MRAuth?.ready||Promise.resolve());rpc("cleanup_old_match_rooms",{}).catch(()=>{});me.name=$("nickname").value.trim()||"玩家";const identity=window.MRAuth?.identity(me.name);if(!identity)throw Error("請先登入或選擇遊客模式");me.id=identity.id;me.token=newToken();me.owner=true;if(identity.mode==="guest")localStorage.setItem("mr_player_id",me.id);localStorage.setItem("mr_player_token",me.token);const c=code();room={code:c,owner:true};players=[{id:me.id,name:me.name,team:null,owner:true,captain:false}];round=1;scores={};spectators=[];chat=[];overtimeThreshold=6;bestFinish={A:null,B:null,C:null};teamCount=2;totalRounds=Number(document.getElementById("createTotalRounds")?.value||7);roundHistory=[];nextPickTeam=null;raceTimes={};mapPicks=[];scoreMapPicks=[];tiePickTeam=null;matchPhase="waiting";initialMapIndex=0;currentMap=null;resultMapKey=null;mapPool=[...officialMapNames];mapStars=Object.fromEntries(officialMaps.map(x=>[x.name,x.stars]));mapCovers={};customMaps=[];templateMode=window.MRTemplates?.selected||null;wheelState=null;templateWinnerId=null;matchMode=templateMode?"standard":(document.getElementById("createMatchMode")?.value||"standard");modeBonus={A:0,B:0};modeWins={A:0,B:0};modeState=matchMode==="solo"?{target:Math.max(1,Math.min(15,Number(document.getElementById("createTarget")?.value||7))),firstMap:(document.getElementById("createFirstMap")?.value||"11城").trim()||"11城"}:matchMode==="asia"?{stage:"king_pick",kingPicks:{}}:null;if(matchMode==="asia")officialPool="league";officialPool=templateMode?"all":matchMode==="asia"?"league":(document.getElementById("createPool")?.value||"all");officialVersion=null;carModeEnabled=templateMode?true:!!document.getElementById("createCarMode")?.checked;timeTrialEnabled=templateMode?false:!!document.getElementById("createTimeTrial")?.checked;timeTrial=null;roomState={...snapshot(),status:"waiting"};try{await rpc("create_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_state:roomState,p_pool:officialPool})}catch(e){if(!/p_pool|function|schema cache/i.test(e.message))throw e;await rpc("create_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_state:roomState})}await refreshRoom().catch(()=>{});saveRoomSession();lastPlayersSignature="";lastMapSignature="";renderRoom();renderMapLibrary();$("roomStatus").textContent="等待玩家加入";screen("room");startPolling();toast("雲端房間已建立！代碼："+c)}catch(e){room=null;toast("建立失敗："+e.message)}}
async function join(){try{
  await (window.MRAuth?.ready||Promise.resolve());
  const c=$("roomCodeInput").value.trim().toUpperCase();if(c.length!==6)return toast("請輸入 6 位房間代碼");
  rpc("cleanup_old_match_rooms",{}).catch(()=>{});
  let sess=null;try{sess=JSON.parse(localStorage.getItem("mr_session_"+c)||"null")}catch{}
  me.name=$("nickname").value.trim()||sess?.name||"玩家";const identity=window.MRAuth?.identity(me.name);if(!identity)throw Error("請先登入或選擇遊客模式");const legacyGuestSession=identity.mode==="guest"&&sess&&(!sess.mode||sess.mode==="guest");me.id=legacyGuestSession?sess.id:identity.id;me.token=sess?.id===me.id?sess.token:newToken();me.spectator=false;
  const s=await rpc("join_match_room",{p_code:c,p_token:me.token,p_player_id:me.id,p_name:me.name});
  room={code:c,owner:false};saveRoomSession();lastPlayersSignature="";lastMapSignature="";lastChatSignature="";lastResultsSignature="";applyState(s);screen(s.status==="active"||s.status==="finished"?"match":"room");startPolling();toast("已加入雲端房間");
}catch(e){toast("加入失敗："+e.message)}}
async function team(t){if(!room)return;if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊伍");if(t==="C"&&teamCount<3)return toast("尚未開啟三隊模式");const p=players.find(x=>x.id===me.id);if(!p)return toast("找不到你的玩家資料");p.team=t;me.team=t;renderRoom();await pushState()}
async function setPlayerTeam(playerId,teamName){
  if(!isRoomOwner())return toast("只有房主可以調整其他玩家隊伍");
  if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊伍");
  try{const s=await rpc("set_match_player_team",{p_code:room.code,p_token:me.token,p_player_id:playerId,p_team:teamName});applyState(s);toast("已更新玩家隊伍");}
  catch(e){toast("調整隊伍失敗："+e.message);}
}
async function setCaptain(playerId){
  if(!isRoomOwner())return toast("只有房主可以指定隊長");
  if(roomState?.status!=="waiting")return toast("比賽開始後不能更換隊長");
  const target=players.find(p=>p.id===playerId);if(!target||!target.team)return toast("請先把玩家分配到隊伍");
  try{const s=await rpc("set_match_captain",{p_code:room.code,p_token:me.token,p_player_id:playerId});applyState(s);toast(`${target.name} 已${target.captain?"取消":"獲指定為"}隊長`);}
  catch(e){toast("指定隊長失敗："+e.message);}
}
async function start(){
  if(!isRoomOwner())return toast("只有房主可以開始比賽");
  if(templateMode){
    if(players.length<2)return toast("轉盤滴血賽至少需要 2 位玩家");
    try{const s=await rpc("start_template_match",{p_code:room.code,p_token:me.token});applyState(s);screen("match");toast("轉盤滴血賽開始！本局地圖："+(currentMap||""));}
    catch(e){toast("開始失敗："+e.message+"（若提示找不到函式，需先執行 migration_1.5.0.sql）")}
    return;
  }
  if(matchMode==="asia"){
    if(players.length!==4)return toast("亞洲盃需要剛好 4 位玩家（目前 "+players.length+" 人）");
    if(officialPool!=="league")return toast("亞洲盃地圖都只有聯賽圖，請先載入聯賽圖池");
    modeBonus={A:0,B:0};modeWins={A:0,B:0};scores={};round=1;raceTimes={};mapPicks=[];scoreMapPicks=[];tiePickTeam=null;initialMapIndex=0;currentMap=null;resultMapKey=null;nextPickTeam=null;
    modeState={stage:"king_pick",kingPicks:{},activeIds:players.map(p=>p.id)};
    roomState.status="active";matchPhase="asia_king_pick";timeTrialEnabled=false;timeTrial=null;
    renderMapPicker();buildResults();renderScores();screen("match");await pushState();
    toast("亞洲盃：每人先選一張自己的王圖（聯賽圖）");return;
  }
  if(mapPool.length<6)return toast("選圖／Ban 流程至少需要 6 張不同地圖");
  if(teamList().some(x=>!players.some(p=>p.team===x)))return toast("每隊都需要至少一位玩家");
  if(players.some(p=>!p.team))return toast("請先把所有玩家分配到隊伍");
  if(teamList().some(x=>!players.some(p=>p.team===x&&p.captain)))return toast("請先由房主各指定一位隊長");
  {const need=modeTeamSize();if(need&&teamList().some(x=>players.filter(p=>p.team===x).length!==need))return toast(`${modeLabel()} 需要每隊剛好 ${need} 人（目前 A ${players.filter(p=>p.team==="A").length} 人、B ${players.filter(p=>p.team==="B").length} 人）`);}
  modeBonus={A:0,B:0};modeWins={A:0,B:0};
  roomState.status="active";mapPicks=[];scoreMapPicks=[];tiePickTeam=null;raceTimes={};initialMapIndex=0;currentMap=null;resultMapKey=null;nextPickTeam=null;
  if(matchMode==="solo"){
    const fm=(modeState&&modeState.firstMap)||"11城";
    if(!mapPool.includes(fm))return toast("首圖「"+fm+"」不在目前地圖池，請改首圖或換圖池");
    scores={};players.forEach(p=>scores[p.id]=0);round=1;
    matchPhase="score_map_active";currentMap=fm;scoreMapPicks=[{round:1,team:"A",action:"pick",map:fm,playerId:me.id,at:Date.now(),first:true}];
    renderMapPicker();buildResults(false);renderScores();screen("match");await pushState();
    toast("單挑搶七開始：首圖 "+fm+"，先到 "+((modeState&&modeState.target)||7)+" 分");return;
  }
  if(matchMode==="solo"){
    const fm=(modeState&&modeState.firstMap)||"11城";
    if(!mapPool.includes(fm))return toast("首圖「"+fm+"」不在目前地圖池，請改首圖或換圖池");
    scores={};players.forEach(p=>scores[p.id]=0);round=1;
    matchPhase="score_map_active";currentMap=fm;scoreMapPicks=[{round:1,team:"A",action:"pick",map:fm,playerId:me.id,at:Date.now(),first:true}];
    renderMapPicker();buildResults(false);renderScores();screen("match");await pushState();
    toast("單挑搶七開始：首圖 "+fm+"，先到 "+((modeState&&modeState.target)||7)+" 分");return;
  }
  if(teamCount>=3){matchPhase="three_pick";timeTrialEnabled=false;timeTrial=null;}
  else if(timeTrialEnabled){matchPhase="time_trial";timeTrial={map:null,runners:{A:null,B:null},rounds:[],winnerTeam:null};}
  else{matchPhase="draft";timeTrial=null;}
  renderMapPicker();buildResults();renderScores();screen("match");await pushState();
  if(matchPhase==="time_trial")toast("計時挑戰賽：請雙方隊長各選一位跑者");
}
function starLabel(n){return "★".repeat(Math.max(1,Math.min(7,Number(n)||3)));}
function sortedMaps(names=mapPool){return [...names].sort((a,b)=>(Number(mapStars[b])||3)-(Number(mapStars[a])||3)||mapPool.indexOf(a)-mapPool.indexOf(b));}

function renderRoomSettings(){
  const owner=isRoomOwner(); const mp=$("roomMapPanel"); if(mp)mp.style.display=owner?"":"none"; const rp=$("roomRulesPanel"); if(rp)rp.style.display=room?"":"none";
  const threshold=$("overtimeThreshold"); if(threshold) threshold.value=String(overtimeThreshold||6);
  const trs=$("totalRoundsSelect");if(trs){trs.value=String(totalRounds);trs.disabled=!owner||roomState?.status==="active";}
  const tt=$("timeTrialToggle");if(tt){tt.checked=!!timeTrialEnabled;tt.disabled=!owner||roomState?.status==="active"||teamCount>=3;if(teamCount>=3)tt.checked=false;}const hint=$("roomSettingsHint"); if(hint) hint.textContent=owner?"只有房主可以修改本房間設定。修改後會同步給所有成員。":"只有房主可以修改本房間設定。";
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
  if(matchMode==="solo"&&tiePickTeam)return tiePickTeam;
  if(matchMode==="solo"&&tiePickTeam)return tiePickTeam;
  const fa=bestFinish.A,fb=bestFinish.B;if(fa===null&&fb===null)return tiePickTeam;if(fa===null)return "A";if(fb===null)return "B";if(fa!==fb)return fa>fb?"A":"B";return tiePickTeam;
}
function renderMapPicker(){
  renderMapLibrary();const order=draftOrder();const step=mapPicks.length,next=order[step];
  const used=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map),...Object.values((modeState&&modeState.kingPicks)||{})];
  const select=$("mapSelect"),previous=select.value;
  const banStepNow=matchPhase==="draft"&&next&&next.action==="ban"?next:null;
  window.currentBanStep=banStepNow?{banRange:banStepNow.banRange,relaxed:banRangeRelaxed(banStepNow,used)}:null;
  const hardOnly=matchPhase==="overtime_pick"&&hardMapsLeft(used);
  select.innerHTML=[7,6,5,4,3,2,1].map(stars=>{const names=sortedMaps().filter(m=>(Number(mapStars[m])||3)===stars&&!used.includes(m)&&banRangeOk(banStepNow,m,used)&&(!hardOnly||stars>=5));return names.length?`<optgroup label="${stars} 星賽道 ${starLabel(stars)}">${names.map(m=>`<option value="${esc(m)}">${esc(mapLabel(m))}</option>`).join("")}</optgroup>`:""}).join("");
  if([...select.options].some(o=>o.value===previous))select.value=previous;
  const mine=players.find(p=>p.id===me.id);let turn=null,canChoose=false,showSelect=false;
  if(matchPhase==="draft"){turn=next;canChoose=!!turn&&!!mine&&mine.team===turn.team&&!!mine.captain;showSelect=!!turn;}
  else if(matchPhase==="overtime_pick"){const t=overtimePicks().length===0?"A":"B";turn={team:t,action:"pick",label:`全速對決加賽：${t} 隊選圖`};canChoose=!!mine&&mine.team===t&&!!mine.captain;showSelect=true;}
  else if(matchPhase==="score_pick"){const t=trailingTeam();turn=t?{team:t,action:"pick",label:matchMode==="solo"?`${t} 隊（積分少／追平）選圖`:`${t} 隊（目前落後方）選圖`}:null;canChoose=!!t&&!!mine&&mine.team===t&&!!mine.captain;showSelect=!!t;}
  else if(matchPhase==="asia_king_pick"){const picked=modeState&&modeState.kingPicks&&modeState.kingPicks[me.id];turn={team:mine?.team||"A",action:"pick",label:picked?"王圖已選，等待其他人":"選你的王圖"};canChoose=!!mine&&!picked&&!me.spectator;showSelect=true;}
  else if(matchPhase==="asia_pick"){const pid=modeState&&modeState.pickerId;turn={team:mine?.team||"A",action:"pick",label:pid?playerName(pid)+" 選圖":"等待決定選圖者"};canChoose=!!mine&&me.id===pid;showSelect=true;}
  else if(matchPhase==="three_pick"){
    if(scoreMapPicks.length===0){turn={team:mine?.team||"A",action:"pick",label:"房主選首圖"};canChoose=!!mine&&!!mine.owner;}
    else{const t=nextPickTeam;turn=t?{team:t,action:"pick",label:`${t} 隊（總分第二名）選圖`}:null;canChoose=!!t&&!!mine&&mine.team===t&&!!mine.captain;}
    showSelect=true;
  }
  let title="",hint="",action="";
  if(matchPhase==="time_trial"){
    title="計時挑戰賽";hint="雙方各派一人跑同一張隨機圖，兩輪取最快成績決定先選圖隊伍；成績不計入總分。";action="計時挑戰進行中";
  }else if(matchPhase==="draft"){
    title=next?next.label:"開場選圖已完成";
    hint=next?`開場階段：${order.map(x=>x.label).join(" → ")}。每隊 Ban 圖一張五星以上、一張五星以下。六步完成後，先跑完兩張王圖。${banStepNow&&banRangeRelaxed(banStepNow,used)?"（本步星級區間已無可用圖，放寬為任意圖）":""}`:"六步驟完成。接下來依序跑完兩隊選出的兩張王圖；兩張都跑完前，不會啟動落後方選圖。";
    action=next?(next.action==="pick"?"選擇王圖":"Ban 禁選地圖"):"開場流程完成";
  }else if(matchPhase==="initial_maps"){
    title=`開場王圖 ${initialMapIndex+1}／2`;hint=`目前地圖：${currentMap?mapLabel(currentMap):"待同步"}。先完成這兩張王圖的比賽，之後才開始由落後方選圖。`;action="開場王圖進行中";
  }else if(matchPhase==="asia_king_pick"){
    title="亞洲盃 · 選王圖";hint="四人各自選一張王圖（聯賽圖），自己的王圖拿第一有 12 分。已選："+Object.keys((modeState&&modeState.kingPicks)||{}).length+"／4。選完後首圖隨機。";action="選擇王圖";
  }else if(matchPhase==="asia_pick"){
    title=turn?turn.label:"亞洲盃選圖";hint="目前積分："+players.map(p=>p.name+" "+(scores[p.id]||0)).join("、")+"。第二名選圖，平分由追平的人選。";action="選擇下一張地圖";
  }else if(matchPhase==="asia_map_active"){
    title="亞洲盃進行中";hint=(modeState&&modeState.stageLabel?modeState.stageLabel+"。":"")+"目前地圖："+(currentMap?mapLabel(currentMap):"待同步")+"。積分："+players.map(p=>p.name+" "+(scores[p.id]||0)).join("、")+"。";action="地圖已鎖定";
  }else if(matchPhase==="overtime_pick"){
    title=turn?turn.label:"全速對決加賽選圖";
    hint=`搶七加賽改打全速對決：打前一隊選一張、只有困難圖（五星以上）${hardOnly?"":"（未用難圖已用完，放寬任意圖）"}，不 Ban，可用「刷新難圖」重抽。兩隊各選一張後依序跑完這兩張。目前比分 A ${teamTotal("A")}：B ${teamTotal("B")}。已選：${overtimePicks().map(x=>x.team+" 隊 "+mapLabel(x.map)).join("、")||"尚未選圖"}。`;
    action="全速對決：選擇加賽地圖";
  }else if(matchPhase==="score_pick"){
    title=turn?turn.label:"比分及最快衝線紀錄完全相同";
    hint=matchMode==="solo"?`目前比分 A ${teamTotal("A")}：B ${teamTotal("B")}，先到 ${(modeState&&modeState.target)||7} 分。積分少的選圖，平分由追平的人選。`:turn?`目前比分 A ${teamTotal("A")}：B ${teamTotal("B")}。兩張王圖都完成後，才依目前累積總分由落後方隊長選下一張地圖。`:"兩隊總分相同，最快衝線紀錄也相同。請房主指定本次選圖隊伍。";
    action=turn?"落後方選擇下一張地圖":"等待房主決定選圖隊伍";
  }else if(matchPhase==="three_pick"){
    title=turn?turn.label:"等待選圖";
    hint=`目前比分 ${teamList().map(x=>x+" "+teamTotal(x)).join("：")}。三隊模式沒有 Ban 圖；首圖由房主選，之後由總分第二名隊伍選圖（同分先看總分、再看上局排名）。`;
    action="選擇下一張地圖";
  }else if(matchPhase==="three_map_active"){
    title="本回合地圖已選定";hint=`目前地圖：${currentMap?mapLabel(currentMap):"待同步"}。完成並提交成績後，依總分決定下一張由第二名隊伍選圖。`;action="地圖已鎖定";
  }else if(matchPhase==="score_map_active"){
    title="本回合地圖已選定";hint=`目前地圖：${currentMap?mapLabel(currentMap):"待同步"}。完成並提交成績後，系統會重新比較總分，再由當時落後方選下一張。`;action="地圖已鎖定";
  }else if(matchPhase==="finished"){title="比賽已結束";hint=`最終比分 A ${teamTotal("A")}：B ${teamTotal("B")}。${roomState?.winner?roomState.winner+" 隊獲勝。":"比賽已完成。"}`;action="流程完成";}
  else{title="等待開賽";hint="等待房主開始比賽。";action="尚未開始";}
  $("mapPickTeam").textContent=title;$("mapPickHint").textContent=hint;$("mapPickAction").textContent=action;
  select.style.display=showSelect?"":"none";$("mapSelectLabel").style.display=showSelect?"":"none";$("confirmMapPick").style.display=showSelect?"":"none";
  select.disabled=!canChoose||select.options.length===0;$("confirmMapPick").disabled=!canChoose||select.options.length===0;
  {const rb=$("refreshHardMap");if(rb){rb.style.display=matchPhase==="overtime_pick"&&showSelect?"":"none";rb.disabled=!canChoose;}}
  $("confirmMapPick").textContent=matchPhase==="overtime_pick"?"確認全速對決選圖":matchPhase==="asia_king_pick"?"確認王圖":matchPhase==="asia_pick"?"確認選圖":matchPhase==="three_pick"?"確認選圖":matchPhase==="score_pick"?"確認落後方選圖":(next?.action==="pick"?"確認選王圖":"確認 Ban 圖");
  const status=$("mapDraftStatus");status.innerHTML=order.map((item,i)=>{const x=mapPicks[i];return `<div class="draftstep ${x?"done":""} ${matchPhase==="draft"&&i===step?"current":""}"><span>${i+1}. ${item.label}</span><b>${x?`${esc(x.map)}${x.action==="ban"?" · BAN":""}`:(matchPhase==="draft"&&i===step?"等待操作":"尚未輪到")}</b></div>`}).join("");
  if(teamCount<3&&matchPhase!=="draft")status.innerHTML+=`<div class="draftstep done"><span>開場王圖 1</span><b>${esc(mapPicks[0]?mapLabel(mapPicks[0].map):"未選")}</b></div><div class="draftstep done"><span>開場王圖 2</span><b>${esc(mapPicks[1]?mapLabel(mapPicks[1].map):"未選")}</b></div>`;
  if(teamCount>=3)status.innerHTML="";
  scoreMapPicks.forEach((x,i)=>{status.innerHTML+=`<div class="draftstep done"><span>${x.overtime?`全速對決加賽選圖（${x.team} 隊）`:teamCount>=3?(i===0?"房主首圖":`第二名選圖 ${i}`):`落後方選圖 ${i+1}（${x.team} 隊）`}</span><b>${esc(mapLabel(x.map))}</b></div>`;});
  const tieControls=$("tieBreakControls");if(tieControls)tieControls.style.display=matchPhase==="score_pick"&&!turn&&isRoomOwner()?"":"none";
  const prompt=$("captainPrompt");if(canChoose){prompt.className="captain-prompt active";prompt.textContent=`隊長提醒：${title}，請從下拉選單操作。提示不會鎖定聊天室或切換畫面。`;}
  else if(matchPhase==="time_trial"){prompt.className="captain-prompt active";prompt.textContent="計時挑戰賽進行中：隊長選跑者、跑者本人填成績。";}
  else if(matchPhase==="draft"&&next){prompt.className="captain-prompt";prompt.textContent=`目前等待 ${next.label}；聊天室可照常使用。`;}
  else if(matchPhase==="overtime_pick"){prompt.className="captain-prompt";prompt.textContent=turn?`全速對決加賽：目前等待 ${turn.team} 隊隊長選一張困難圖；聊天室可照常使用。`:"全速對決加賽選圖中。";}
  else if(matchPhase==="score_pick"){prompt.className="captain-prompt";prompt.textContent=turn?`目前由 ${turn.team} 隊隊長選圖；聊天室可照常使用。`:"總分與最快紀錄皆相同，等待房主指定選圖隊伍；聊天室可照常使用。";}
  else if(matchPhase==="three_pick"){prompt.className="captain-prompt";prompt.textContent=scoreMapPicks.length===0?"等待房主選首圖；聊天室可照常使用。":(turn?`目前由 ${turn.team} 隊（總分第二名）隊長選圖；聊天室可照常使用。`:"等待決定選圖隊伍。");}
  else{prompt.className="captain-prompt";prompt.textContent="目前階段不需要隊長操作地圖；聊天室可照常使用。";}
  window.currentMapDraftStep=step;window.currentMapDraftTurn=turn;
  const racing=["initial_maps","score_map_active","three_map_active","template_active","asia_map_active"].includes(matchPhase);
  $("resultInputs").style.display=racing?"":"none";$("submitResults").style.display=racing&&!me.spectator?"":"none";$("submitResults").disabled=!myResultReady();$("submitResults").textContent=raceTimes[me.id]!==undefined?"更新我的成績":"提交我的成績";
  renderTimeTrial();
  if(racing)$("matchRound").textContent=matchPhase==="template_active"?`第 ${round} 局 · ${currentMap?mapLabel(currentMap):"地圖待定"}`:round<=totalRounds?`第 ${round} 回合 · ${currentMap?mapLabel(currentMap):"地圖待定"}`:`加時第 ${round-totalRounds} 回合 · ${currentMap?mapLabel(currentMap):"地圖待定"}`;
}
function buildResults(preserve=true){ if(window.MRCentral)window.MRCentral.onRender();
  const mine=players.find(p=>p.id===me.id);
  const previous=preserve&&resultMapKey===currentMap?document.querySelector('[data-my-time]')?.value||"":"";
  resultMapKey=currentMap;
  $("matchRound").textContent=`${round<=totalRounds?`第 ${round} 回合`:`加時第 ${round-totalRounds} 回合`} · ${currentMap?mapLabel(currentMap):"地圖待定"}`;
  const rows=players.map(p=>{
    const submitted=raceTimes[p.id];
    const isMine=p.id===me.id&&(matchMode!=="asia"||asiaActiveIds().includes(me.id));
    const status=submitted===undefined?"尚未提交":(Number(submitted)<0?"已提交：未完成":`已提交：${formatTime(submitted)}`);
    return `<div class="resultrow"><label>${esc(p.name)} (${p.team||"未分隊"})<small class="muted">${status}</small>${isMine?`<input data-my-time type="text" inputmode="text" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="分:秒:百分秒，例如 01:23:45" value="${submitted!==undefined&&Number(submitted)>=0?formatTime(submitted):esc(previous)}"><label class="checkrow dnfrow"><input type="checkbox" data-my-dnf ${Number(submitted)<0?"checked":""}> 未完成（本回合 0 分）</label>`:""}</label></div>`;
  }).join("");
  $("resultInputs").innerHTML=rows;
  const count=Object.keys(raceTimes).length;$("roundState").textContent=`已提交 ${count}/${players.length} 人`;
  const input=document.querySelector('[data-my-time]'),dnf=document.querySelector('[data-my-dnf]');
  const syncDnf=()=>{if(input&&dnf)input.disabled=dnf.checked;$("submitResults").disabled=!myResultReady();};
  if(input)input.addEventListener("input",syncDnf);
  if(dnf)dnf.addEventListener("change",syncDnf);
  syncDnf();
  $("submitResults").textContent=raceTimes[me.id]!==undefined?"更新我的成績":"提交我的成績";
}
/* 1.2.8 成績格式：分:秒:百分秒（01:00:00），相容舊三位毫秒 */
function parseTime(s){let normalized=String(s||"").trim().replace(/[：；;.]/g,":");let m=normalized.match(/^(\d{1,2}):([0-5]?\d):(\d{1,3})$/);if(!m)return null;const frac=m[3].length===3?+m[3]:(+m[3].padEnd(2,"0"))*10;return (+m[1])*60000+(+m[2])*1000+frac}
function formatTime(ms){ms=Math.max(0,Number(ms)||0);const min=Math.floor(ms/60000),sec=Math.floor(ms%60000/1000),centi=Math.floor(ms%1000/10);return `${String(min).padStart(2,"0")}:${String(sec).padStart(2,"0")}:${String(centi).padStart(2,"0")}`}
function myResultReady(){const dnf=document.querySelector("[data-my-dnf]");if(dnf&&dnf.checked)return true;return !!parseTime(document.querySelector("[data-my-time]")?.value||"")}

/* ---------- 1.2.8 計時挑戰賽 ---------- */
function ttBest(team){const vals=(timeTrial?.rounds||[]).map(r=>r[team]).filter(v=>v!==null&&v!==undefined);return vals.length?Math.min(...vals):null}
function ttDecide(){
  const done=(timeTrial.rounds||[]).filter(r=>r.A!==null&&r.A!==undefined&&r.B!==null&&r.B!==undefined);
  if(done.length<2)return null;
  const ba=Math.min(...done.map(r=>r.A)),bb=Math.min(...done.map(r=>r.B));
  if(ba===bb)return "tie";
  return ba<bb?"A":"B";
}
function ttName(id){return players.find(p=>p.id===id)?.name||"—"}
let lastTtSig="";
function renderTimeTrial(){
  const panel=$("timeTrialPanel");if(!panel)return;
  const show=matchPhase==="time_trial"&&timeTrial;
  panel.style.display=show?"":"none";
  if(!show){lastTtSig="";return}
  const tt=timeTrial,mine=players.find(p=>p.id===me.id);
  const sig=JSON.stringify([tt,players.map(p=>[p.id,p.name,p.team,p.captain]),me.id,me.spectator]);
  if(sig===lastTtSig)return;
  const prevInput=panel.querySelector("[data-tt-time]")?.value||"";
  lastTtSig=sig;
  const curRound=(tt.rounds||[]).length;
  const cur=tt.rounds[curRound-1];
  const roundDone=cur&&cur.A!==null&&cur.A!==undefined&&cur.B!==null&&cur.B!==undefined;
  let html=`<h3>⏱ 計時挑戰賽</h3>`;
  html+=tt.map?`<p class="muted">隨機圖：<b class="tt-map">${esc(tt.map)}</b>（${starLabel(mapStars[tt.map])}）· 兩位跑者跑同一張圖，成績不計分</p>`
    :`<p class="muted">雙方隊長各選一位跑者（選定後不能換），兩隊都選好後隨機抽圖。</p>`;
  for(const team of ["A","B"]){
    const rid=tt.runners?.[team];
    html+=`<div class="scoreline"><span>${team} 隊跑者</span><b>${rid?esc(ttName(rid)):"尚未選定"}</b></div>`;
    if(!rid&&mine&&mine.team===team&&mine.captain&&!me.spectator){
      const opts=players.filter(p=>p.team===team).map(p=>`<option value="${esc(p.id)}">${esc(p.name)}${p.id===me.id?"（自己）":""}</option>`).join("");
      html+=`<div class="joinrow"><select data-tt-runner="${team}">${opts}</select><button class="secondary" data-tt-pick="${team}">確認跑者</button></div>`;
    }
  }
  if(tt.map){
    (tt.rounds||[]).forEach((r,i)=>{
      html+=`<div class="scoreline"><span>第 ${i+1} 輪</span><b>A ${r.A!==null&&r.A!==undefined?formatTime(r.A):"待填"} · B ${r.B!==null&&r.B!==undefined?formatTime(r.B):"待填"}</b></div>`;
    });
    const ba=ttBest("A"),bb=ttBest("B");
    if(ba!==null&&bb!==null)html+=`<p class="muted">目前最快：A ${formatTime(ba)} · B ${formatTime(bb)}${ba===bb?"（同秒）":`，${ba<bb?"A":"B"} 隊領先`}</p>`;
    const myTeam=mine&&tt.runners&&tt.runners[mine.team]===me.id?mine.team:null;
    if(myTeam&&cur&&!roundDone&&(cur[myTeam]===null||cur[myTeam]===undefined)){
      html+=`<label>第 ${curRound} 輪我的成績（分:秒:百分秒）</label><div class="joinrow"><input data-tt-time type="text" inputmode="text" autocomplete="off" spellcheck="false" placeholder="例如 01:23:45" value="${esc(prevInput)}"><button class="secondary" data-tt-submit>提交</button></div>`;
    }else if(myTeam&&cur&&!roundDone){
      html+=`<p class="muted">本輪成績已提交，等待對方跑者。</p>`;
    }
  }
  panel.innerHTML=html;
  panel.querySelectorAll("[data-tt-pick]").forEach(b=>b.onclick=async()=>{
    const team=b.dataset.ttPick,sel=panel.querySelector(`[data-tt-runner="${team}"]`);
    if(!sel||!sel.value)return toast("請選擇跑者");
    if(timeTrial.runners[team])return toast("跑者已鎖定，不能更換");
    timeTrial.runners[team]=sel.value;
    if(timeTrial.runners.A&&timeTrial.runners.B&&!timeTrial.map){
      timeTrial.map=mapPool[Math.floor(Math.random()*mapPool.length)];
      timeTrial.rounds=[{A:null,B:null}];
      toast(`隨機圖：${timeTrial.map}，開始第 1 輪`);
    }
    lastTtSig="";renderTimeTrial();await pushState();
  });
  const submitBtn=panel.querySelector("[data-tt-submit]");
  if(submitBtn)submitBtn.onclick=async()=>{
    const ms=parseTime(panel.querySelector("[data-tt-time]")?.value||"");
    if(ms===null)return toast("請輸入有效時間，格式：分:秒:百分秒，例如 01:23:45");
    const team=mine.team,round=timeTrial.rounds[timeTrial.rounds.length-1];
    if(!round||round[team]!==null&&round[team]!==undefined)return toast("本輪已提交");
    round[team]=ms;
    if(round.A!==null&&round.A!==undefined&&round.B!==null&&round.B!==undefined){
      const decision=ttDecide();
      if(decision==="tie"){timeTrial.rounds.push({A:null,B:null});toast("兩隊最快成績完全同秒，再加一輪！");}
      else if(decision){timeTrial.winnerTeam=decision;matchPhase="draft";toast(`${decision} 隊計時挑戰獲勝，先選圖！`);}
      else{timeTrial.rounds.push({A:null,B:null});toast("第 1 輪完成，開始第 2 輪");}
    }else toast("成績已提交，等待對方跑者");
    lastTtSig="";renderTimeTrial();renderMapPicker();await pushState();
  };
}
async function submit(){
  if(!room)return toast("尚未加入房間");
  if(!["initial_maps","score_map_active","three_map_active","template_active","asia_map_active"].includes(matchPhase))return toast("目前不是可提交成績的比賽階段");
  const dnf=document.querySelector('[data-my-dnf]');
  const input=document.querySelector('[data-my-time]'),timeMs=dnf&&dnf.checked?-1:parseTime(input?.value||"");
  if(timeMs===null)return toast("請輸入有效時間，格式：分:秒:百分秒，例如 01:23:45，或勾選未完成");
  $("submitResults").disabled=true;
  try{
    const s=await rpc(matchPhase==="template_active"?"submit_template_result":"submit_match_result",{p_code:room.code,p_token:me.token,p_time_ms:timeMs});if(window.MRTemplates)MRTemplates.recordBest(currentMap,timeMs);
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
function teamTotal(t){return allScorePlayers().filter(p=>p.team===t).reduce((n,p)=>n+(scores[p.id]||0),0)+(Number(modeBonus?.[t])||0)}
function renderScores(){$("scoreA").textContent=teamTotal("A");$("scoreB").textContent=teamTotal("B");
  {const ml=$("matchModeLabel");if(ml)ml.textContent=room?`賽制：${modeLabel()}${matchMode==="solo"?`（先到 ${(modeState&&modeState.target)||7} 分，首圖 ${(modeState&&modeState.firstMap)||"11城"}）`:matchMode==="asia"&&modeState&&modeState.stageLabel?`（${modeState.stageLabel}）`:""}`:"";}
  if($("scoreC"))$("scoreC").textContent=teamTotal("C");
  if($("scoreCBox"))$("scoreCBox").style.display=teamCount>=3?"":"none";
  if($("vsC"))$("vsC").style.display=teamCount>=3?"":"none";
  const ub=$("undoRoundBtn");if(ub)ub.style.display=(roundHistory.length&&Object.keys(raceTimes).length===0&&(isRoomOwner()||players.find(p=>p.id===me.id)?.captain))?"":"none";const owner=isRoomOwner();const activeIds=new Set(players.map(p=>p.id));$("scoreTable").innerHTML=allScorePlayers().map(p=>`<div class="scoreline"><span>${esc(p.name)} · ${p.team||"未分隊"}${activeIds.has(p.id)?"":"（暫離）"}</span><span><b>${scores[p.id]||0} 分</b>${owner&&activeIds.has(p.id)&&p.id!==me.id?` <button class="kickBtn" data-kick="${esc(p.id)}">踢出</button>`:""}</span></div>`).join("");document.querySelectorAll("#scoreTable [data-kick]").forEach(b=>b.onclick=()=>kickPlayer(b.dataset.kick));}
$("createRoom").onclick=create;$("joinRoom").onclick=join;$("joinA").onclick=()=>team("A");$("joinB").onclick=()=>team("B");if($("joinC"))$("joinC").onclick=()=>team("C");
if($("addTeamBtn"))$("addTeamBtn").onclick=async()=>{if(!isRoomOwner())return toast("只有房主可以加第三隊");if(roomState?.status!=="waiting")return toast("比賽開始後不能切換隊伍數");teamCount=3;timeTrialEnabled=false;renderRoom();await pushState();toast("已開啟三隊模式；計時挑戰賽不適用，已停用")};$("startMatch").onclick=start;$("submitResults").onclick=submit;$("confirmMapPick").onclick=async()=>{
  const mine=players.find(p=>p.id===me.id),chosen=$("mapSelect").value;if(!mine||!chosen)return toast("請選擇有效地圖");
  if(matchPhase==="draft"){
    const order=draftOrder(),step=mapPicks.length,next=order[step];if(!next||step>=order.length)return toast("開場選圖／Ban 流程已完成");
    if(mine.team!==next.team||!mine.captain)return toast("目前不是你隊伍的操作回合");
    const usedMaps=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map)];
    if(!mapPool.includes(chosen)||usedMaps.includes(chosen))return toast("請選擇尚未使用的有效地圖");
    if(!banRangeOk(next,chosen,usedMaps))return toast(next.banRange==="high"?"這一步 Ban 圖必須選五星以上的圖":"這一步 Ban 圖必須選五星以下的圖（不含五星）");
    mapPicks.push({round:step+1,team:next.team,action:next.action,map:chosen,playerId:me.id,at:Date.now(),stage:"opening"});
    if(mapPicks.length===draftLength()){matchPhase="initial_maps";initialMapIndex=0;currentMap=mapPicks[0].map;buildResults(false);}
    renderMapPicker();renderChat();
    if(matchPhase==="initial_maps")toast(`開場王圖 1／2：${currentMap}，請開始比賽並輸入成績`);else toast(`${next.label}：${chosen}`);
    await pushState();
  }else if(matchPhase==="three_pick"){
    if(scoreMapPicks.length===0){if(!mine.owner)return toast("首圖由房主選圖");}
    else{if(!nextPickTeam)return toast("尚未決定選圖隊伍");if(mine.team!==nextPickTeam||!mine.captain)return toast(`目前由 ${nextPickTeam} 隊（總分第二名）隊長選圖`);}
    if(!mapPool.includes(chosen)||scoreMapPicks.map(x=>x.map).includes(chosen))return toast("請選擇尚未使用的地圖");
    scoreMapPicks.push({round,team:mine.team,action:"pick",map:chosen,playerId:me.id,at:Date.now()});
    matchPhase="three_map_active";currentMap=chosen;
    renderMapPicker();buildResults(false);toast(`下一張圖：${mapLabel(chosen)}`);await pushState();
  }else if(matchPhase==="asia_king_pick"){
    if(!modeState)modeState={stage:"king_pick",kingPicks:{}};
    modeState.kingPicks=modeState.kingPicks||{};
    if(modeState.kingPicks[me.id])return toast("你已選過王圖");
    if(!mapPool.includes(chosen)||Object.values(modeState.kingPicks).includes(chosen))return toast("請選擇尚未被選的聯賽圖");
    modeState.kingPicks[me.id]=chosen;
    if(Object.keys(modeState.kingPicks).length>=4){
      const usedK=Object.values(modeState.kingPicks);
      const rest=mapPool.filter(m=>!usedK.includes(m));
      const first=rest[Math.floor(Math.random()*rest.length)];
      modeState={...modeState,stage:"ffa",stageLabel:"四人混戰（9局）",firstMap:first,kingQueue:players.map(p=>({playerId:p.id,map:modeState.kingPicks[p.id]})),activeIds:players.map(p=>p.id),ffaRound:1};
      matchPhase="asia_map_active";currentMap=first;round=1;
      toast("王圖選完！首圖隨機："+first);
    }else toast("王圖已選："+chosen+"，等待其他人");
    renderMapPicker();buildResults(false);await pushState();
  }else if(matchPhase==="asia_pick"){
    if(!modeState||me.id!==modeState.pickerId)return toast("目前不是你選圖");
    const duelStage=["duel23","bo3"].includes(modeState.stage);if(!mapPool.includes(chosen)||(duelStage?(modeState.duelUsed||[]).includes(chosen):[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map),...Object.values(modeState.kingPicks||{}),modeState.firstMap].includes(chosen)))return toast("請選擇尚未使用的聯賽圖");if(duelStage){modeState.duelUsed=[...(modeState.duelUsed||[]),chosen];}
    scoreMapPicks.push({round,team:mine.team,action:"pick",map:chosen,playerId:me.id,at:Date.now()});
    matchPhase="asia_map_active";currentMap=chosen;
    renderMapPicker();buildResults(false);toast("下一張圖："+chosen);await pushState();
  }else if(matchPhase==="overtime_pick"){
    const picks=overtimePicks(),teamName=picks.length===0?"A":"B";
    if(picks.length>=2)return toast("全速對決兩隊都已選圖");
    if(mine.team!==teamName||!mine.captain)return toast(`全速對決加賽：目前由 ${teamName} 隊隊長選圖`);
    const usedMaps=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map)];
    if(!mapPool.includes(chosen)||usedMaps.includes(chosen))return toast("請選擇尚未使用或 Ban 的地圖");
    if(hardMapsLeft(usedMaps)&&(Number(mapStars[chosen])||3)<5)return toast("全速對決只有困難圖（五星以上）");
    scoreMapPicks.push({round:totalRounds+picks.length+1,team:teamName,action:"pick",map:chosen,playerId:me.id,at:Date.now(),overtime:true,speedDuel:true});
    if(picks.length===0){toast(`全速對決：A 隊選 ${chosen}，接著 B 隊選一張`);}
    else{matchPhase="score_map_active";currentMap=overtimePicks()[0].map;buildResults(false);toast(`全速對決開始：先跑 A 隊選的 ${currentMap}，再跑 B 隊選的 ${chosen}`);}
    renderMapPicker();await pushState();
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
/* 全速對決（搶七加賽）難圖刷新：隨機抽一張五星以上未用圖當候選，可重複按刷新重抽 */
if($("refreshHardMap"))$("refreshHardMap").onclick=()=>{
  const used=[...mapPicks.map(x=>x.map),...scoreMapPicks.map(x=>x.map),...Object.values((modeState&&modeState.kingPicks)||{})];
  const hard=sortedMaps().filter(m=>(Number(mapStars[m])||3)>=5&&!used.includes(m));
  if(!hard.length)return toast("已沒有未使用的難圖（五星以上）");
  const pick=hard[Math.floor(Math.random()*hard.length)];
  $("mapSelect").value=pick;renderMapPicker();toast(`難圖刷新：${mapLabel(pick)}（${mapStars[pick]} 星），不滿意可再刷新`);
};
$("saveConfig").onclick=()=>{const u=$("supabaseUrl").value.trim().replace(/\/rest\/v1\/?$/i,"").replace(/\/$/,"");localStorage.setItem("mr_url",u);localStorage.setItem("mr_key",$("supabaseKey").value.trim());$("supabaseUrl").value=u;$("configStatus").textContent="設定已儲存。";toast("已儲存連線設定")};
$("supabaseUrl").value=localStorage.getItem("mr_url")||DEFAULT_URL;$("supabaseKey").value=localStorage.getItem("mr_key")||DEFAULT_KEY;
$("redeemAdmin").onclick=redeemAdmin;
$("saveRoomSettings")?.addEventListener("click",saveRoomSettings);
$("saveTotalRounds")?.addEventListener("click",async()=>{if(!isRoomOwner())return toast("只有房主可以修改對局數");if(roomState?.status==="active")return toast("比賽開始後不能修改對局數");totalRounds=Number($("totalRoundsSelect").value||7);await pushState();toast(`已將對局數設為 ${totalRounds} 局`)});
$("timeTrialToggle")?.addEventListener("change",async e=>{
  if(!isRoomOwner()){e.target.checked=!!timeTrialEnabled;return toast("只有房主可以修改計時挑戰賽")}
  if(roomState?.status==="active"){e.target.checked=!!timeTrialEnabled;return toast("比賽開始後不能修改計時挑戰賽")}
  timeTrialEnabled=e.target.checked;await pushState();toast(timeTrialEnabled?"已開啟計時挑戰賽":"已關閉計時挑戰賽");
});
/* 主題切換：原主題（預設保留）／冰之女皇，localStorage 記憶 */
(function(){
  const apply=t=>{document.body.classList.toggle("theme-tsaritsa",t==="tsaritsa");
    document.querySelectorAll("[data-theme-pick]").forEach(b=>b.classList.toggle("active",b.dataset.themePick===t));};
  apply(localStorage.getItem("mr_theme")==="tsaritsa"?"tsaritsa":"original");
  document.querySelectorAll("[data-theme-pick]").forEach(b=>b.addEventListener("click",()=>{
    const t=b.dataset.themePick;localStorage.setItem("mr_theme",t);apply(t);
    toast(t==="tsaritsa"?"已切換：冰之女皇 ❄":"已切換：原主題");
  }));
})();
/* 液態玻璃開關：localStorage 記憶，預設開啟 */
(function(){
  const apply=on=>{document.body.classList.toggle("no-glass",!on);const t=$("glassToggle");if(t)t.checked=on;};
  apply(localStorage.getItem("mr_glass")!=="off");
  $("glassToggle")?.addEventListener("change",e=>{
    localStorage.setItem("mr_glass",e.target.checked?"on":"off");apply(e.target.checked);
    toast(e.target.checked?"已開啟液態玻璃效果":"已關閉液態玻璃效果");
  });
})();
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
function renderChat(){
  const sorted=[...chat].sort((a,b)=>(a.at||0)-(b.at||0));
  $("chatMessages").innerHTML=sorted.map(x=>{
    const scope=x.scope||"team";
    const tag=scope==="all"?"全":(x.team?x.team+"隊":"隊");
    return `<div class="chatmsg"><span class="chat-tag ${scope}">${tag}</span><b>${esc(x.name)}：</b>${esc(x.text)}</div>`;
  }).join("")||'<span class="muted">尚無訊息</span>';
  const el=$("chatMessages");el.scrollTop=el.scrollHeight;
}
if($("chatScopeBtn"))$("chatScopeBtn").onclick=()=>{chatScope=chatScope==="all"?"team":"all";$("chatScopeBtn").textContent=chatScope==="all"?"全":"隊";toast(chatScope==="all"?"發送給所有人":"只發送給自己隊伍")};
$("sendChat").onclick=async()=>{if(me.spectator||!me.team)return toast("觀眾不能發送聊天訊息");let v=$("chatInput").value.trim();if(!v)return;chat.push({scope:chatScope,team:me.team,name:me.name,text:v,at:Date.now(),playerId:me.id});$("chatInput").value="";renderChat();await pushState();refreshRoom()};
$("chatInput")?.addEventListener("keydown",e=>{if(e.key==="Enter")$("sendChat").click()});
const notice=$("connectionNotice");if(notice)notice.textContent="已連線；建立房間後可分享 6 位代碼給其他裝置。";
{const cm=$("createMatchMode");const syncSolo=()=>{const el=$("soloOpts");if(el)el.style.display=cm&&cm.value==="solo"?"":"none";const cp=$("createPool");if(cp&&cm&&cm.value==="asia")cp.value="league";};if(cm){cm.addEventListener("change",syncSolo);syncSolo();}}
resumeLastRoom();

window.MR={get me(){return me},get room(){return room},get players(){return players},get scores(){return scores},
 get chat(){return chat},get matchPhase(){return matchPhase},get currentMap(){return currentMap},
 get round(){return round},get teamCount(){return teamCount},get totalRounds(){return totalRounds},
 get nextPickTeam(){return nextPickTeam},get scoreMapPicks(){return scoreMapPicks},get mapPicks(){return mapPicks},
 get roundHistory(){return roundHistory},get raceTimes(){return raceTimes},get roomState(){return roomState},
 rpc,toast,applyState,teamTotal,teamList,mapLabel,parseTime,formatTime,isRoomOwner,refreshRoom,pushState,renderChat,buildResults,renderMapPicker};
