/* チーム共有画面。秘密の鍵やメールを名簿へ表示しない。DBのRLS/RPCが最終的な権限を判定する。 */
(() => {
 'use strict';
 const app=document.getElementById('app'),dialog=document.getElementById('editor'),fields=document.getElementById('fields');
 const M=window.TeamModel;
 const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
 const get=(k)=>{try{return localStorage.getItem('agape.'+k)||'';}catch{return '';}};
 const put=(k,v)=>{try{localStorage.setItem('agape.'+k,v);}catch{}};
 let pointPick=new Set();
 let data=null,key='',admin=false,squad='main',tab='events',eventId=new URLSearchParams(location.search).get('event')||'',past=false,selected='',actor=get('actor')||'管理者',busy=false,edit=null,memberNumberDesc=false;
 let year=M.yearFor(M.today(),4),calendarMonth=M.today().slice(0,7),timer;
 const roleName={player:'選手',staff:'スタッフ',ac:'AC',guest:'体験・ゲスト'};
 const actionName={grant_admin:'管理者権限を付与',set_role:'権限を変更',answer:'出欠を更新',member:'名簿を更新',archive_member:'メンバーの利用状態を変更',delete_member:'メンバーを完全削除',event:'予定を保存',delete_event:'予定を削除',guest:'助っ人を更新',delete_guest:'助っ人を削除',notice:'伝達事項を更新',ledger:'会計を保存',delete_ledger:'会計を削除',bib:'ビブスを更新',settings:'設定を更新',rotate_link:'共有リンクを変更',undo_answer:'出欠を取り消し',points_charge:'ポイントをチャージ',points_adjust:'ポイントを増減',points_request:'ポイント追加を申請',points_request_cancel:'ポイント申請を取り消し'};
 const money=v=>Number(v).toLocaleString('ja-JP')+'円';
 const dateLabel=d=>new Intl.DateTimeFormat('ja-JP',{month:'numeric',day:'numeric',weekday:'short',timeZone:'Asia/Tokyo'}).format(new Date(d+'T12:00:00+09:00'));
 const btn=(label,act,attrs='',cls='secondary small')=>`<button type="button" class="${cls}" data-action="${act}" ${attrs}>${esc(label)}</button>`;
 const empty=text=>`<div class="empty">${esc(text)}</div>`;
 const memberName=id=>data.members.find(m=>m.id===id)?.name||'全員';
 const numberCollator=new Intl.Collator('ja',{numeric:true,sensitivity:'base'});
 const byMemberNumber=(a,b)=>{const an=String(a.number||'').trim(),bn=String(b.number||'').trim();if(!an&&!bn)return numberCollator.compare(a.name,b.name);if(!an)return 1;if(!bn)return -1;return numberCollator.compare(an,bn)||numberCollator.compare(a.name,b.name);};
 const members=()=>data.members.filter(m=>m.squad===squad&&m.active).sort(byMemberNumber);
 const attr=(key,value)=>`data-${key}="${esc(value)}"`;
 const answer=(ev,mid)=>data.answers.find(a=>a.event_id===ev&&a.member_id===mid);
 // 参加費ポイント。残数の正はDB側で計算し、0以下の新規「出席」はDBが拒否する。画面は案内だけ。
 const pointsOn=()=>!!data.points_start;
 const pointsFor=mid=>mid&&mid===data.me?.id?data.me.points:data.points?.[mid];
 const pointsCounted=e=>pointsOn()&&e?.squad==='main'&&e.points_target!==false&&e.event_date>=data.points_start;
 const pointsFree=e=>pointsOn()&&e?.squad==='main'&&e.points_target===false;
 const pointsBlocked=(e,mid)=>{const p=pointsFor(mid);return pointsCounted(e)&&!!p&&p.remaining<=0&&answer(e.id,mid)?.status!=='yes';};
 // 予定の終了（終了時刻、なければその日の終わり。日本時間）後は、管理者以外の出欠・助っ人の変更をDBが拒否する。
 const eventLocked=e=>!!e&&new Date(e.event_date+'T'+(e.end_time?e.end_time.slice(0,5)+':00':'23:59:59')+'+09:00')<=new Date();
 const canAnswer=e=>admin||!eventLocked(e);
 const lockNote='<p class="hint lock-note">🔒 終了した予定のため、出欠は確定しました。修正が必要な場合は管理者に依頼してください。</p>';
 // 会計の記録・修正は管理者と会計係（メイン会計だけ）。
 const canLedger=()=>admin||(!!data.can_treasurer&&squad==='main');
 const guestFee=()=>data.finance?.guest_fee??300;
 const roleOf=m=>m.is_admin?'admin':m.is_treasurer?'treasurer':'member';
 const remainClass=n=>n<=0?'zero':n===1?'low':'';
 function pointsBox(){
  const p=data.me?.points;if(!p||!pointsOn()||squad!=='main')return '';
  const req=data.my_point_requests?.[0];
  return '<div class="points-box" aria-label="参加費ポイント"><div class="points-remain '+remainClass(p.remaining)+'"><span>残数</span><b>'+p.remaining+'</b></div><div class="points-total"><span>累計</span><b>'+p.total+'</b></div><div class="points-action">'+(M.today()<data.points_start?'<small>'+esc(Number(data.points_start.slice(5,7))+'/'+Number(data.points_start.slice(8,10)))+'から開始</small>':'')+(req?'<small>申請中 '+money(req.amount)+'</small>'+btn('申請を取り消す','point-request-cancel',attr('id',req.id)):btn('追加申請','point-request'))+'</div></div>';
 }
 function toast(message,error=false){const el=document.getElementById('toast');el.textContent=message;el.className=error?'error':'';el.style.display='block';clearTimeout(timer);timer=setTimeout(()=>el.style.display='none',5500);}
 function gate(message=''){
  app.innerHTML=`<section class="panel gate"><span class="eyebrow">TEAM NOTE</span><h1>自分の出欠を、<br>すぐ回答。</h1><p>メインメンバーはGoogleでログインしてください。登録メールから自動で紐づくので、名前を選ぶ操作はありません。</p>${message?`<p class="inline-error">${esc(message)}</p>`:''}${Auth.loggedIn()?`<h2>新しく参加する</h2><p>管理者から聞いた4桁コードで登録できます。</p><form id="signup-form"><label class="field">名前<input name="name" required maxlength="80" autocomplete="name"></label><label class="field">参加コード（数字4桁）<input name="code" required inputmode="numeric" pattern="[0-9]{4}" minlength="4" maxlength="4" autocomplete="off"></label><button>メンバー登録する</button></form>${btn('別のGoogleアカウントで入り直す','logout')}`:`${btn('Googleでログイン','signin','','')}<p class="hint">新しい方も、ログイン後に4桁の参加コードで登録できます。</p>`}</section>`;
 }

 function render(){
  if(!data)return;
  const sel=members().find(m=>m.id===selected);
  const nav=[['events','出欠'],['members','名簿'],['annual','参加回数'],...(admin||data.finance?[['ledger','会計']]:[]),['history','変更履歴'],...(admin?[['settings','設定']]:[])];
  const box=pointsBox();
  app.innerHTML=`<section class="heading${box?' with-points':''}"><div class="heading-title"><span class="eyebrow">${admin?'MANAGER DESK':'TEAM NOTE'}</span><h1>${esc(data.team)} <span class="tag">${admin?'管理者':data.me?'メイン':'ジュニア・共同編集'}</span></h1><div class="muted">出欠も、チームのことも。ここから。</div></div>${box}<div class="actor">${data.me?`<strong>${esc(data.me.name)}さん</strong>`:`<label for="actor">入力者（履歴用）</label><input id="actor" maxlength="80" placeholder="管理担当者名" value="${esc(actor)}">`}${!admin&&data.can_admin?btn('管理画面','manage'):''}${admin&&!key?btn('自分の出欠へ','my-page'):''}${btn('更新','refresh')}${btn('閉じる','logout')}</div></section>
  <nav class="nav" role="tablist" aria-label="管理項目">${nav.map(([k,l])=>`<button role="tab" aria-selected="${tab===k}" data-action="tab" data-tab="${k}">${l}</button>`).join('')}</nav>
  ${tab==='events'?eventsView(sel):tab==='members'?membersView():tab==='annual'?annualView():tab==='ledger'?ledgerView():tab==='bibs'?bibsView():tab==='settings'?settingsView():historyView()}`;
 }
 function parking(e){const count=M.count(data,e).cars;return e.asks_car?'<strong class="parking-count '+(count>=16?'parking-over':'')+'">'+count+'台'+(count>=16?'（16台以上）':'')+'</strong>':'—';}
 function mine(e){if(!data.me||e.squad!=='main')return '';const s=answer(e.id,data.me.id)?.status;return '<span class="calendar-mine '+(s||'unknown')+'" title="自分の出欠">'+(s==='yes'?'○出席':s==='no'?'×欠席':'未回答')+'</span>';}
 function calendarView(){
  const [y,m]=calendarMonth.split('-').map(Number),offset=new Date(Date.UTC(y,m-1,1)).getUTCDay(),days=new Date(Date.UTC(y,m,0)).getUTCDate();
  const events=data.events.filter(e=>e.squad===squad&&e.event_date.startsWith(calendarMonth)).sort((a,b)=>(a.start_time||'').localeCompare(b.start_time||''));
  let cells='<div class="calendar-day blank" aria-hidden="true"></div>'.repeat(offset);
  for(let day=1;day<=days;day++){const date=calendarMonth+'-'+String(day).padStart(2,'0');cells+='<div class="calendar-day '+(date===M.today()?'today':'')+'"><span class="calendar-number">'+day+'</span>'+events.filter(e=>e.event_date===date).map(e=>'<button class="calendar-event" data-action="open-event" '+attr('id',e.id)+' aria-label="'+esc(dateLabel(date)+' '+e.place+'の出欠を開く')+'"><strong>'+esc(e.start_time?.slice(0,5)||'時間未定')+'</strong><span>'+esc(e.place||'場所未定')+'</span><span>駐車希望 '+parking(e)+'</span>'+mine(e)+'</button>').join('')+'</div>';}
  cells+='<div class="calendar-day blank" aria-hidden="true"></div>'.repeat((7-(offset+days)%7)%7);
  return '<section class="panel calendar-panel"><div class="section-head"><h2>'+y+'年'+m+'月</h2><div class="actions">'+btn('前月','calendar-prev')+btn('今月','calendar-today')+btn('翌月','calendar-next')+'</div></div><p class="hint">カレンダー内の予定、または下のイベントカードから出欠ページを開けます。駐車希望は出席者と助っ人の合計です。'+(data.me?'枠で囲んだ「○出席／×欠席／未回答」は自分の出欠です。':'')+'</p><div class="calendar-grid">'+['日','月','火','水','木','金','土'].map(d=>'<div class="calendar-weekday">'+d+'</div>').join('')+cells+'</div></section>';
 }
 function eventsView(sel){
  if(eventId){const e=data.events.find(e=>e.id===eventId);if(e)return eventView(e);eventId='';}
  const list=data.events.filter(e=>e.squad===squad&&(past?e.event_date<M.today():e.event_date>=M.today())).sort((a,b)=>(a.event_date+(a.start_time||'')).localeCompare(b.event_date+(b.start_time||'')));if(past)list.reverse();
  return calendarView()+'<div class="section-head"><div><h2>イベント一覧</h2><p class="hint">カードの見出しから参加状況を確認できます。自分の回答は「出欠を回答する」から。</p></div>'+(admin?btn('＋ 予定を作る','event-new','',''):'')+'</div><div class="toolbar">'+btn(past?'これからの予定':'過去の予定','past')+(admin?btn('＋ メンバー追加','member-new'):'')+'</div><div class="event-card-list">'+list.map(e=>{const a=sel?answer(e.id,sel.id):null,c=M.count(data,e);return '<article class="panel home-event"><button class="event-card-heading" data-action="open-event" '+attr('id',e.id)+' aria-label="'+esc(dateLabel(e.event_date)+' '+(e.place||'場所未定')+'の出欠を開く')+'"><span class="home-date"><span>'+Number(e.event_date.slice(5,7))+'月</span><strong>'+Number(e.event_date.slice(8,10))+'</strong></span><span class="home-event-title"><span class="tag">'+(e.kind==='match'?'試合':'練習')+'</span>'+(pointsFree(e)?'<span class="tag warn">ポイント対象外</span>':'')+'<strong>'+esc(e.place||'場所未定')+'</strong><span class="muted">'+esc(dateLabel(e.event_date))+' · '+esc(e.start_time?.slice(0,5)||'時間未定')+(e.end_time?' – '+esc(e.end_time.slice(0,5)):'')+'</span></span><span aria-hidden="true">›</span></button><div class="home-event-counts"><span>出席 <strong>'+c.total+'人</strong></span><span>駐車希望 '+parking(e)+'</span></div>'+(sel?'<p><strong>'+esc(sel.name)+'さんの出欠：</strong>'+(a?.status==='yes'?'○ 出席':a?.status==='no'?'× 欠席':'未回答')+'</p>'+(canAnswer(e)?btn('出欠を回答する','answer',attr('ev',e.id)+' '+attr('mid',sel.id),'home-answer'):lockNote):'')+(admin?'<div class="actions" style="margin-top:12px">'+btn('共有','share-event',attr('id',e.id))+'</div>':'')+'</article>';}).join('')+'</div>'+(list.length?'':empty('予定がまだありません。'));
 }
 function juniorRows(e){return `<section class="panel junior-roster"><h3>${esc(dateLabel(e.event_date))} の出欠一覧</h3>${members().map(m=>{const a=answer(e.id,m.id);const attrs=attr('ev',e.id)+' '+attr('mid',m.id);return `<div class="junior-row"><div><strong>${esc(m.name)}</strong><div class="hint">${esc(roleName[m.member_role])} ${esc(m.grade)} · ${a?.status==='yes'?'出席':a?.status==='no'?'欠席':'未回答'}</div></div><div class="actions">${btn('○ 出席','quick',attrs+' data-status="yes"',a?.status==='yes'?'small chosen':'secondary small')}${btn('× 欠席','quick',attrs+' data-status="no"',a?.status==='no'?'small chosen':'secondary small')}${btn('詳細','answer',attrs)}</div></div>`}).join('')||empty('名簿にメンバーを追加してください。')}<p class="hint">各行のボタンで保存します。詳細から未回答に戻す・伝達事項を入力できます。</p></section>`;}
 function syncPlate(){const f=document.getElementById('edit-form'),plate=f.elements.vehicle_plate;if(!plate)return;const car=f.elements.car;const mode=car?.type==='checkbox'?(car.checked?'yes':f.elements.uses_bicycle?.checked?'bicycle':'no'):car?.value;const needs=f.elements.status?.value==='yes'&&(mode==='yes'||mode==='bicycle');plate.required=needs&&!edit?.hasPlate;plate.disabled=!needs;plate.closest('label').hidden=!needs;}
 function eventView(e){const own=data.me?answer(e.id,data.me.id):null,c=M.count(data,e);const gs=data.guests.filter(g=>g.event_id===e.id);return `<div class="section-head"><div><h2>${esc(dateLabel(e.event_date))} ${esc(e.place)}</h2><div class="muted">メンバー ${members().length}人 · 助っ人 ${gs.filter(g=>g.status==='yes').length}人出席</div></div><div class="actions">${admin?btn('共有','share-event',attr('id',e.id)):''}${btn('名前リストを出力','export-names',attr('id',e.id))}${admin?btn('Excelを出力','export-event',attr('id',e.id),''):''}${btn('イベント一覧へ戻る','event-back')}</div></div>
  <section class="panel">${data.me?'<p>自分の出欠：<strong>'+(own?.status==='yes'?'○ 出席':own?.status==='no'?'× 欠席':'未回答')+'</strong></p>'+(canAnswer(e)?'':lockNote)+'<div class="actions">'+(canAnswer(e)?btn('自分の出欠を登録・変更','answer',attr('ev',e.id)+' '+attr('mid',data.me.id),''):'')+(pointsCounted(e)&&data.me.points?'<span class="points-inline '+remainClass(data.me.points.remaining)+'">ポイント残数 <b>'+data.me.points.remaining+'</b></span>':'')+'</div>'+(pointsBlocked(e,data.me.id)?'<p class="inline-error">ポイント残数が0のため「出席」を選べません。チャージをして画面上部の「追加申請」をしてください。</p>':''):''}${pointsFree(e)?'<p><span class="tag warn">ポイント対象外</span> この予定は出席してもポイントを使いません。</p>':''}<p><strong>時間：</strong>${esc(e.start_time?.slice(0,5)||'時間未定')}${e.end_time?' – '+esc(e.end_time.slice(0,5)):''}</p><p>${e.deadline?'回答期限：'+esc(dateLabel(e.deadline)):''} ${e.booking_person?'予約担当：'+esc(e.booking_person):''}</p><p class="note">${esc(e.note)}</p><div class="metrics"><div><b>${c.total}</b>出席（助っ人${c.guests}）</div><div><b>${c.no}</b>欠席</div><div><b>${c.unknown}</b>未回答</div><div><b class="${c.cars>=16?'parking-over':''}">${e.asks_car?c.cars:'—'}</b>車${e.asks_car&&c.cars>=16?'（16台以上）':''}</div></div>${admin?(eventLocked(e)?'<p class="hint">この予定は終了しています。メンバーは出欠を変更できません（管理者は修正できます）。</p>':'')+'<p class="hint">各参加者の「回答・修正」から代理で出欠を変更できます。</p><div class="actions">'+btn('予定を編集','event-edit',attr('id',e.id))+btn('予定を複製','event-copy',attr('id',e.id))+'</div>':''}</section>
  <div class="table-wrap"><table><thead><tr><th>番号</th><th>名前</th><th>区分</th><th>出欠</th><th>車</th><th>備考</th><th>操作</th></tr></thead><tbody>${members().map(m=>{const a=answer(e.id,m.id);return `<tr><td>${esc(m.number)}</td><td>${esc(m.name)}</td><td>${roleName[m.member_role]}</td><td class="${a?.status||'unknown'}">${a?.status==='yes'?'○ 出席':a?.status==='no'?'× 欠席':'未回答'}</td><td>${a?.uses_bicycle?'自転車':a?.car==='yes'?'利用する':a?.car==='no'?'利用しない':'—'}${admin&&a?.vehicle_plate?`<div class="hint">${esc(a.vehicle_plate)}</div>`:''}</td><td class="note">${esc(a?.note)}</td><td>${admin||(canAnswer(e)&&(squad==='junior'||data.me?.id===m.id))?btn('回答・修正','answer',`${attr('ev',e.id)} ${attr('mid',m.id)}`):'—'}</td></tr>`;}).join('')}</tbody></table></div>
  <div class="section-head"><h3>この日の助っ人</h3>${canAnswer(e)?btn('＋ ゲストを追加','guest-new',attr('ev',e.id),''):''}</div>${gs.length?`<div class="table-wrap"><table><thead><tr><th>名前</th><th>声掛け担当</th><th>出欠</th><th>車</th><th>伝達事項</th><th></th></tr></thead><tbody>${gs.map(g=>{const canManage=admin||(canAnswer(e)&&(squad==='junior'||g.created_by===data.me?.id));return `<tr><td>${esc(g.name)}</td><td>${esc(g.invited_by)}</td><td>${g.status==='yes'?'○ 出席':'× 欠席'}</td><td>${g.uses_bicycle?'自転車':g.car?'利用する':'利用しない'}${admin&&g.vehicle_plate?`<div class="hint">${esc(g.vehicle_plate)}</div>`:''}</td><td class="note">${esc(g.note)}</td><td>${canManage?btn('修正','guest-edit',attr('id',g.id))+btn('削除','delete-guest',attr('id',g.id),'danger small'):'—'}</td></tr>`;}).join('')}</tbody></table></div>`:empty('助っ人はまだ登録されていません。')}${admin?`<p>${btn('この予定を削除','delete-event',attr('id',e.id),'danger small')}</p>`:''}`;}
 function pointRequestsPanel(where){const reqs=data.point_requests||[];if(!reqs.length)return '';return '<section class="panel point-requests"><h3>ポイントの追加申請（'+reqs.length+'件）</h3><p class="hint">PayPayの入金を確認してから「'+(where==='ledger'?'会計に記録':'チャージする')+'」で付与してください。会計の記録とポイントの付与が同時に行われます。</p>'+reqs.map(r=>'<div class="history"><div><b>'+esc(memberName(r.member_id))+'</b> · '+money(r.amount)+'（'+(r.amount/data.charge_unit*data.charge_points)+'ポイント）<small> '+esc(new Date(r.created_at).toLocaleString('ja-JP'))+'</small></div><div class="actions">'+(where==='ledger'?btn('会計に記録','ledger-charge',attr('id',r.member_id)+' '+attr('request',r.id),'small'):btn('チャージする','point-charge',attr('id',r.member_id)+' '+attr('request',r.id),'small'))+btn('却下','point-request-cancel',attr('id',r.id),'danger small')+'</div></div>').join('')+'</section>';}
 function membersView(){const list=data.members.filter(m=>m.squad===squad&&(m.active||admin)).slice().sort((a,b)=>memberNumberDesc?-byMemberNumber(a,b):byMemberNumber(a,b));const pts=admin&&squad==='main'&&!!data.points;
  const pointCells=m=>{if(!pts)return '';const p=data.points[m.id]||{remaining:0,total:0};return `<td class="num"><span class="points-cell ${remainClass(p.remaining)}">${p.remaining}</span></td><td class="num">${p.total}</td><td>${m.active?btn('チャージ','point-charge',attr('id',m.id)):''}</td>`;};
  return (pts?pointRequestsPanel():'')+`<div class="section-head"><div><h2>メンバー名簿</h2><div class="hint">${squad==='junior'?'名前と区分だけで追加できます。':'Googleの登録メールと自動で紐づきます。名簿の追加・編集は管理者が行います。'} 番号の見出しで昇順・降順を切り替えられます。</div></div><div class="actions">${pts?btn('選択更新','point-adjust'):''}${admin||squad==='junior'?btn('＋ 追加','member-new','',''):''}</div></div>${pts?`<p class="hint">ポイント残数 = 累計 − ${esc(data.points_start||'開始日')}以降の「出席」回答数（未来の予定も含む）。「チャージ」は入金額に応じて付与し、「選択更新」はチェックしたメンバーの累計を増減します（無料デー・修正用）。</p>`:''}<div class="table-wrap"><table><thead><tr>${pts?'<th>選択</th>':''}<th><button type="button" class="table-sort" data-action="member-number-sort">番号 ${memberNumberDesc?'▼':'▲'}</button></th><th>名前</th>${pts?'<th class="num">ポイント残数</th><th class="num">ポイント累計</th><th></th>':''}<th>区分</th><th>学年</th><th>所属・Jr.情報</th><th>代理入力者</th><th>背番号</th><th></th></tr></thead><tbody>${list.map(m=>`<tr>${pts?`<td>${m.active?`<input type="checkbox" class="point-pick" aria-label="${esc(m.name)}を選択" ${attr('id',m.id)} ${pointPick.has(m.id)?'checked':''}>`:''}</td>`:''}<td>${esc(m.number)}</td><td>${esc(m.name)}${m.active?'':'（削除済み）'}</td>${pointCells(m)}<td>${roleName[m.member_role]}</td><td>${esc(m.grade)}</td><td class="note">${esc(m.affiliation)}</td><td>${esc(m.proxy_name)}</td><td>${esc(m.jersey)}</td><td>${m.active&&(admin||squad==='junior')?btn('編集','member-edit',attr('id',m.id)):''}${admin&&m.squad==='main'?roleControl(m):''}${admin?btn(m.active?'メンバーを削除':'元に戻す','archive',`${attr('id',m.id)} data-active="${!m.active}"`,m.active?'danger small':'secondary small'):''}${admin&&!m.active?btn('完全に削除','delete-member',attr('id',m.id),'danger small'):''}</td></tr>`).join('')}</tbody></table></div>${members().length?'':empty('最初のメンバーを追加しましょう。')}`;}
 // 権限：一般／会計係（会計だけ編集）／管理者。自分の権限は変更できない。Googleメールのない人は一般のみ。
 function roleControl(m){const r=roleOf(m),label={member:'一般',treasurer:'会計係',admin:'管理者'};
  if(!m.active)return r==='member'?'':'<span class="tag">'+label[r]+'</span>';
  if(m.id===data.me?.id)return '<span class="tag">'+label[r]+'（自分）</span>';
  const can=!!m.email;return '<label class="role-pick-label">権限 <select class="role-pick" '+attr('id',m.id)+' aria-label="'+esc(m.name)+'さんの権限">'+[['member','一般'],['treasurer','会計係'],['admin','管理者']].map(([v,l])=>'<option value="'+v+'" '+(v===r?'selected':'')+' '+(!can&&v!=='member'?'disabled':'')+'>'+l+'</option>').join('')+'</select></label>'+(can?'':'<div class="hint">Googleメール登録後に選べます</div>');}
 function annualView(){const [start,end]=M.yearRange(year,data.year_start_month);return `<div class="section-head"><h2>年度別の参加回数</h2><div class="toolbar"><label for="year">年度</label><input class="timeline-year" id="year" type="number" min="2000" max="2100" value="${year}"></div></div><p class="hint">${start} 〜 ${Number(end.slice(0,4))}年${data.year_start_month}月1日の前日。今日までの「出席」回答を集計（未来の予定は除く）。過去の記録を登録すると反映されます。起算月は管理者が変更できます。</p><div class="table-wrap"><table><thead><tr><th>番号</th><th>名前</th><th>区分</th><th class="num">参加回数</th></tr></thead><tbody>${data.members.filter(m=>m.squad===squad).sort(byMemberNumber).map(m=>`<tr><td>${esc(m.number)}</td><td>${esc(m.name)}${m.active?'':'（休会）'}</td><td>${roleName[m.member_role]}</td><td class="num">${M.annual(data,m,year)}回</td></tr>`).join('')}</tbody></table></div>`;}
 // 会計の概要（柴野さん案）。チャージ残高＝チャージ入金−メンバー参加数×参加費−返金、余剰金＝回ごとの積み増し、口座残高＝両方の合計。
 function financeCards(){const f=data.finance;if(!f||squad!=='main')return '';const plus=(label,v)=>v?' ＋ '+label+' '+money(v):'',minus=(label,v)=>v?' − '+label+' '+money(v):'';
  return `<div class="ledger-summary finance-summary"><div class="panel"><span class="muted">① チャージ残高</span><b class="${f.charge_balance<0?'no':''}">${money(f.charge_balance)}</b><small class="hint">チャージ入金 ${money(f.charge_in)} − メンバー参加 ${f.member_count}人×${money(f.point_value)}${minus('退会時の返金',f.refunds)}</small></div><div class="panel"><span class="muted">② 余剰金</span><b class="${f.surplus<0?'no':''}">${money(f.surplus)}</b><small class="hint">${f.opening?'開始残高 '+money(f.opening)+' ＋ ':''}メンバー参加 ${money(f.member_fees)} ＋ 助っ人など ${money(f.session_income)}（${f.guest_count}人） − グラウンド代 ${money(f.session_expense)}${plus('その他の収入',f.other_income)}${minus('イベント等の支出',f.other_expense)}</small></div><div class="panel"><span class="muted">③ 口座残高</span><b>${money(f.account_balance)}</b><small class="hint">① ＋ ②。実際の口座残高と一致するか確認してください</small></div></div>`;}
 function ledgerNote(r){const parts=[];
  if(r.event_id){const ev=data.events.find(x=>x.id===r.event_id);if(ev)parts.push('対象：'+dateLabel(ev.event_date)+' '+(ev.place||''));}
  if(r.charge_member_id)parts.push('チャージ：'+memberName(r.charge_member_id)+'（'+(r.planned?'未確定のため未付与':(r.received/data.charge_unit*data.charge_points)+'ポイント')+'）');
  if(r.refund_member_id)parts.push('退会時の返金：'+memberName(r.refund_member_id)+'（'+(r.planned?'未確定のため未反映':(r.expense/(data.finance?.point_value||1))+'ポイント差し引き')+'）');
  return parts.map(x=>'<div class="hint">'+esc(x)+'</div>').join('');}
 function ledgerView(){if(squad!=='main'&&!admin)return empty('会計は管理者のみ閲覧できます。');const editable=canLedger();const l=M.ledger(data,squad);
  return (squad==='main'&&editable?pointRequestsPanel('ledger'):'')+financeCards()+`<div class="section-head"><div><h2>${squad==='main'?'メイン':'ジュニア'}会計</h2><div class="hint">${editable?'回ごとにグラウンド代（支出）・メンバー参加数・助っ人の参加費を記録します。記入・修正できます。':'お金の流れはメンバー全員が見られます。記録・修正は会計係・管理者が行います。'}</div></div>${editable?btn('＋ 会計を記録','ledger-new','',''):''}</div><div class="ledger-summary"><div class="panel"><span class="muted">予定を含む見込み</span><b>${money(l.projected)}</b></div><div class="panel"><span class="muted">収入 / 支出（実績）</span><b style="font-size:18px">${money(l.income)} / ${money(l.expense)}</b></div></div>
  <p class="hint">開始残高 ${money(data[squad+'_opening'])}。「収入」は実際に口座に入るお金（助っ人の参加費×人数、チャージなど）。メンバーの参加はチャージ済みのポイントで払うため「メンバー参加」の人数だけ記録し、収入には入れません。未確定の予定は残高に含めません。</p><div class="table-wrap"><table><thead><tr><th>日付</th><th>内容</th><th>区分</th><th class="num">支出</th><th class="num">メンバー参加</th><th class="num">参加費</th><th class="num">人数</th><th class="num">収入</th><th class="num">差引</th><th class="num">実績残高</th><th>備考</th>${editable?'<th></th>':''}</tr></thead><tbody>${l.rows.slice().reverse().map(r=>`<tr><td>${r.entry_date}</td><td>${esc(r.description)}${ledgerNote(r)}</td><td>${r.planned?'予定':'実績'}</td><td class="num">${money(r.expense)}</td><td class="num">${r.member_people?r.member_people+'人':'—'}</td><td class="num">${money(r.fee)}</td><td class="num">${r.people}</td><td class="num">${money(r.received)}</td><td class="num">${money(r.net)}</td><td class="num">${money(r.balance)}</td><td class="note">${esc(r.note)}</td>${editable?`<td>${btn('編集','ledger-edit',attr('id',r.id))}${btn('削除','delete-ledger',attr('id',r.id),'danger small')}</td>`:''}</tr>`).join('')}</tbody></table></div>${l.rows.length?'':empty('会計記録はまだありません。')}`;}
 function bibsView(){return `<div class="section-head"><h2>ジュニアビブス貸出表</h2>${btn('＋ ビブス追加','bib-new','','')}</div><p class="panel flow">${esc(data.bib_guide)}</p><div class="table-wrap"><table><thead><tr><th>番号</th><th>貸出先</th><th>状態</th><th>貸出日</th><th>返却日</th><th>備考</th><th></th></tr></thead><tbody>${data.bibs.map(b=>`<tr><td>${esc(b.number)}</td><td>${b.member_id?esc(memberName(b.member_id)):'—'}</td><td>${({available:'未貸出',loaned:'貸出中',return_due:'回収予定',returned:'返却済み'})[b.state]}</td><td>${b.loan_date||'—'}</td><td>${b.return_date||'—'}</td><td class="note">${esc(b.note)}</td><td>${btn('編集','bib-edit',attr('id',b.id))}</td></tr>`).join('')}</tbody></table></div>`;}
 function historyView(){return `<div class="section-head"><h2>みんなの変更履歴</h2></div><p class="hint">直近200件を表示。メインの入力者名はログイン情報、ジュニア・管理者は入力した名前です。出欠は、その後に同じ回答が変更されていなければ取り消せます。</p><div class="panel">${data.history.filter(h=>!h.squad||h.squad==='main').map(h=>{const v=h.after_value||h.before_value||{};return `<div class="history"><div><b>${esc(h.actor)}</b> · ${actionName[h.action]||esc(h.action)}<div class="hint">${h.entity.startsWith('answer:')?esc(memberName(h.entity.split(':')[2]))+' · '+esc(v.status==='yes'?'出席':v.status==='no'?'欠席':'未回答'):esc(v.name||v.description||v.number||'')}</div><small>${esc(new Date(h.created_at).toLocaleString('ja-JP'))}</small></div>${h.action==='answer'&&(admin||((squad==='junior'||h.entity.split(':')[2]===data.me?.id)&&canAnswer(data.events.find(x=>x.id===h.entity.split(':')[1]))))&&!data.history.some(x=>x.id>h.id&&x.entity===h.entity)?btn('取り消す','undo',`data-history="${h.id}"`):''}</div>`;}).join('')||empty('まだ変更履歴はありません。')}</div>`;}
 function settingsView(){return `<div class="settings"><h2>チーム設定</h2><div class="panel"><p>年度起算月：${data.year_start_month}月</p><p>参加費（メンバー1回分・ポイント1つの金額）：${money(data.main_fee)}</p><p>助っ人の参加費：${money(guestFee())}</p><p>ポイント制の開始日：${data.points_start?esc(data.points_start):'停止中'}（${money(data.charge_unit)}で${data.charge_points}ポイント）</p><p class="hint">年度起算月・開始残高を変更すると集計が変わります。</p>${btn('設定を変更','settings-edit','','')}</div><h3>参加コード</h3><div class="panel"><p>新しいメンバーへ伝える4桁コード：<strong>${esc(data.registration_code)}</strong></p><p class="hint">Googleログイン後にこのコードと名前で登録できます。チーム外へ公開しないでください。</p>${btn('参加コードを変更','registration-code')}</div><h3>メンバーに案内する</h3><div class="panel"><p>このURLをメンバーに共有してください。登録したGoogleメールでログインすると、自分の出欠が表示されます。</p><a href="./team.html">メンバー画面を開く</a>${btn('メンバー用URLをコピー','copy-main-link')}</div></div>`;}
 const field=(name,label,value='',type='text',options={})=>`<label class="field ${options.wide?'wide':''}">${esc(label)}<input name="${name}" type="${type}" value="${esc(value)}" ${options.required?'required':''} ${options.min!==undefined?'min="'+options.min+'"':''} ${options.max!==undefined?'max="'+options.max+'"':''} ${options.maxlength?'maxlength="'+options.maxlength+'"':''}></label>`;
 const area=(name,label,value='')=>`<label class="field wide">${esc(label)}<textarea name="${name}" maxlength="2000">${esc(value)}</textarea></label>`;
 const check=(name,label,value)=>`<label class="field check"><input type="checkbox" name="${name}" ${value?'checked':''}>${esc(label)}</label>`;
 const select=(name,label,value,options,disabled=[])=>`<label class="field">${esc(label)}<select name="${name}">${options.map(([v,l])=>`<option value="${esc(v)}" ${String(v)===String(value)?'selected':''} ${disabled.includes(v)?'disabled':''}>${esc(l)}</option>`).join('')}</select></label>`;
 function eventPresets(v){
  const events=data.events.filter(e=>e.squad===squad), ranked=values=>{const counts=new Map();for(const value of values.filter(Boolean))counts.set(value,(counts.get(value)||0)+1);return [...counts].sort((a,b)=>b[1]-a[1]||a[0].localeCompare(b[0],'ja')).map(([value])=>value);};
  const places=ranked(events.map(e=>e.place?.trim())),slots=ranked(events.filter(e=>e.start_time&&e.end_time).map(e=>e.start_time.slice(0,5)+'|'+e.end_time.slice(0,5)));
  return select('place_preset','登録済みの場所から選ぶ',places.includes(v.place)?v.place:'',[['','新しい場所・直接入力'],...places.map(x=>[x,x])])+select('time_preset','登録済みの時間帯から選ぶ',[v.start_time?.slice(0,5),v.end_time?.slice(0,5)].join('|'),[['','新しい時間帯・直接入力'],...slots.map(x=>[x,x.replace('|',' ～ ')])])+'<p class="hint wide">登録回数の多い順です。選択すると下の入力欄に反映されます。直接入力した場所・時間帯も保存後に候補へ加わります。</p>';
 }
 function openShare(e){
  edit=null;const share=M.shareEvent(e,data.team,location.origin,location.pathname);
  document.querySelector('#edit-form button[type="submit"]').hidden=true;
  fields.innerHTML='<h2>イベントを共有</h2><p class="hint wide">送信先はLINE・メール側で選べます。チーム内に共有してください。出欠・車のナンバー・管理者用の鍵は共有しません。</p><textarea class="wide" aria-label="共有する内容" readonly>'+esc(share.body)+'</textarea><div class="actions wide"><a class="button" target="_blank" rel="noopener noreferrer" href="https://line.me/R/share?text='+encodeURIComponent(share.body)+'">LINEで共有</a><a class="button secondary" href="mailto:?subject='+encodeURIComponent(share.title)+'&body='+encodeURIComponent(share.body)+'">メールで共有</a>'+btn('リンクをコピー','copy-event',attr('id',e.id))+'</div>';
  document.getElementById('form-error').textContent='';dialog.showModal();
 }
 function openForm(type,v={},extra={}){
  document.querySelector('#edit-form button[type="submit"]').hidden=false;
  edit={type,id:v.id||null,...extra};let html='';let title='';
  if(type==='member'){title=v.id?'メンバーを編集':'メンバー・体験ゲストを追加';html=(admin&&squad==='main'?field('email','Googleログイン用メール',v.email,'email'): '')+field('name','名前',v.name,'text',{required:true,maxlength:80})+select('member_role','区分',v.member_role||'player',Object.entries(roleName))+field('number','名簿番号',v.number,'text',{maxlength:20})+field('grade','学年',v.grade)+field('affiliation','所属・Jr.サッカー情報',v.affiliation)+field('proxy_name','代理入力者',v.proxy_name)+field('jersey','ユニフォーム背番号',v.jersey,'text',{maxlength:20});}
  if(type==='event'){title=extra.copy?'予定を複製':v.id?'予定を編集':'予定を作る';if(extra.copy)edit.id=null;html=(extra.copy?'<p class="wide template-note">日程・締切を入れ直してください。出欠と助っ人は複製しません。</p>':'')+field('event_date','日程',extra.copy?'':v.event_date||M.today(),'date',{required:true})+select('kind','種類',v.kind||'practice',[['practice','練習'],['match','試合']])+eventPresets(v)+field('start_time','開始時刻',v.start_time?.slice(0,5),'time')+field('end_time','終了時刻',v.end_time?.slice(0,5),'time')+field('place','場所',v.place)+field('deadline','回答期限',extra.copy?'':v.deadline,'date')+field('booking_person','予約担当',v.booking_person)+check('asks_car','車の回答を集める',v.asks_car??squad==='main')+(squad==='main'?check('points_target','ポイント対象（出席でポイントを1つ使う）',v.points_target??true)+'<p class="hint wide">大会など参加費を集めない予定はチェックを外してください。</p>':'')+area('note','注意事項',v.note)+(!v.id?check('share_after_save','保存後にLINE・メール共有画面を開く',false):'');}
  if(type==='answer'){title=memberName(extra.mid)+'さんの回答';const e=data.events.find(e=>e.id===extra.ev);const blocked=pointsBlocked(e,extra.mid);html=select('status','出欠',v.status||'',[['','未回答'],['yes',blocked?'○ 出席（ポイント不足）':'○ 出席'],['no','× 欠席']],blocked?['yes']:[])+(blocked?'<p class="inline-error wide">ポイント残数が0のため「出席」を選べません。チャージをしてポイントの追加申請をしてください。</p>':pointsCounted(e)&&pointsFor(extra.mid)&&v.status!=='yes'?'<p class="hint wide">出席にするとポイントを1つ使います（残数 '+pointsFor(extra.mid).remaining+'）。</p>':'')+(e.asks_car?select('car','車の利用予定は？',v.uses_bicycle?'bicycle':v.car||'',[['','未回答'],['yes','利用する'],['no','利用しない'],['bicycle','バイク']])+field('vehicle_plate','車・バイクのナンバー全体（例：横浜 300 あ 1234）',v.vehicle_plate||((extra.mid===data.me?.id?data.me:data.members.find(m=>m.id===extra.mid))?.vehicle_plate)||'','text',{maxlength:40,wide:true}):'')+area('note','遅刻など、この日の伝達事項',v.note)+'<p class="hint wide">「未回答」は回答とこの日の伝達を取り消します。</p>';}
  if(type==='guest'){title=v.id?'助っ人を修正':'この日の助っ人を追加';html=field('name','助っ人の名前',v.name,'text',{required:true,maxlength:80})+(data.me&&!admin?`<p>声掛け担当：${esc(v.id?v.invited_by:data.me.name)}</p>`:field('invited_by','声掛け担当',v.id?v.invited_by:data.me?.name||actor))+select('status','出欠',v.status||'yes',[['yes','○ 出席'],['no','× 欠席']])+(data.events.find(e=>e.id===(extra.ev||v.event_id))?.asks_car?check('car','車の利用予定は？ 利用する',v.car)+check('uses_bicycle','バイクを利用する',v.uses_bicycle)+field('vehicle_plate','車・バイクのナンバー全体（例：横浜 300 あ 1234）',v.vehicle_plate,'text',{maxlength:40,wide:true}):'')+area('note','伝達事項',v.note);edit.ev=extra.ev||v.event_id;}
  if(type==='ledger'){const main=squad==='main';title=v.id?'会計を修正':extra.request?'チャージを会計に記録':'会計を記録';
   const evOpts=data.events.filter(e=>e.squad==='main'&&(e.event_date<=M.today()||e.id===v.event_id)).sort((a,b)=>b.event_date.localeCompare(a.event_date)).slice(0,40).map(e=>[e.id,dateLabel(e.event_date)+' '+(e.place||'場所未定')+(e.points_target===false?'（ポイント対象外）':'')]);
   html=field('entry_date','日付',v.entry_date||M.today(),'date',{required:true})+field('description','用途・内容',v.description,'text',{required:true,maxlength:200})
    +(main?select('event_id','対象の予定（回ごとの記録）',v.event_id||'',[['','予定に紐づけない'],...evOpts])+'<p class="hint wide">予定を選ぶと、その日の出席者数（メンバー・助っ人）を下の欄に入れます。ポイント対象外の予定（大会など）はメンバー参加を0にします。グラウンド代は支出に入力してください。</p>':'')
    +field('expense',main?'支出（グラウンド代・イベント費用など／円）':'支出（円）',v.expense??0,'number',{required:true,min:0,max:100000000})
    +(main?field('member_people','メンバー参加数（ポイント払いの人数）',v.member_people??0,'number',{required:true,min:0,max:10000}):'')
    +field('fee',main?'助っ人などの参加費（円 / 人）':'参加費（円 / 人）',v.fee??(main&&!v.id?guestFee():data[squad+'_fee']),'number',{required:true,min:0,max:1000000})
    +field('people',main?'参加費を徴収した人数（助っ人など）':'実際に徴収した人数',v.people??0,'number',{required:true,min:0,max:10000})
    +field('income','実収入（空欄なら参加費×人数）',v.income,'number',{min:0,max:100000000})+check('planned','まだ予定・未確定の記録',v.planned)
    +(squad==='main'&&data.charge_unit?select('charge_member_id','チャージしたメンバー（チャージの記録だけ）',v.charge_member_id||'',[['','チャージではない'],...data.members.filter(m=>m.squad==='main'&&(m.active||m.id===v.charge_member_id)).sort(byMemberNumber).map(m=>[m.id,m.name])])+'<p class="hint wide">メンバーを選ぶと、実収入（空欄なら参加費×人数）'+money(data.charge_unit)+'ごとに'+data.charge_points+'ポイントを自動で付与します。支出は0にしてください。修正・削除するとポイントも直ります。未確定の記録には付与しません。</p>':'')
    +(main&&data.charge_unit?select('refund_member_id','退会時に返金したメンバー（返金の記録だけ）',v.refund_member_id||'',[['','返金ではない'],...data.members.filter(m=>m.squad==='main').sort(byMemberNumber).map(m=>[m.id,m.name+(m.active?'':'（削除済み）')])])+'<p class="hint wide">返金したメンバーを選ぶと、残りポイント×参加費を支出に入れます。保存するとその分のポイントを差し引き、チャージ残高から返金額を引きます。</p>':'')
    +area('note','備考',v.note);}
  if(type==='bib'){title='ビブスの貸出・返却';html=field('number','ビブス番号',v.number,'text',{required:true,maxlength:20})+select('member_id','貸出先',v.member_id||'',[['','未指定'],...data.members.filter(m=>m.squad==='junior'&&m.active).map(m=>[m.id,m.name])])+select('state','状態',v.state||'available',[['available','未貸出'],['loaned','貸出中'],['return_due','回収予定'],['returned','返却済み']])+field('loan_date','貸出日',v.loan_date,'date')+field('return_date','返却日',v.return_date,'date')+area('note','備考',v.note);}
  if(type==='point-charge'){const m=data.members.find(x=>x.id===extra.mid),req=(data.point_requests||[]).find(r=>r.id===extra.request);title=(m?.name||'')+'さんにチャージ';html=field('amount','PayPayで受け取った金額（円）',req?.amount||data.charge_unit,'number',{required:true,min:data.charge_unit,max:100000,wide:true})+'<p class="hint wide">'+money(data.charge_unit)+'ごとに'+data.charge_points+'ポイント付与します。現在の残数 '+(data.points?.[extra.mid]?.remaining??0)+' / 累計 '+(data.points?.[extra.mid]?.total??0)+'</p>'+check('ledger','メイン会計にも収入として記録する',true);}
  if(type==='point-adjust'){const names=[...pointPick].map(memberName);title='選択したメンバーのポイントを増減';html='<p class="wide">対象（'+names.length+'人）：'+esc(names.join('、'))+'</p>'+field('delta','増減するポイント（例：1、-1）',1,'number',{required:true,min:-100,max:100})+field('reason','理由',v.reason||'無料デー','text',{required:true,maxlength:200});}
  if(type==='point-request'){title='ポイントの追加申請';html=field('amount','チャージした金額（円）',data.charge_unit,'number',{required:true,min:data.charge_unit,max:100000,wide:true})+'<p class="hint wide">会計係（柴野さん）へ連絡し、PayPayで支払ってから申請してください。'+money(data.charge_unit)+'ごとに'+data.charge_points+'ポイント。会計係が入金を確認するとポイントが入ります。</p>';}
  if(type==='registration-code'){title='参加コードを変更';html=field('code','数字4桁の参加コード',data.registration_code,'text',{required:true,maxlength:4});}
  if(type==='settings'){title='設定を変更';html=field('year_start_month','年度の起算月',data.year_start_month,'number',{required:true,min:1,max:12})+field('main_fee','メンバーの参加費（1回分＝ポイント1つの金額）',data.main_fee,'number',{required:true,min:0,max:1000000})+field('guest_fee','助っ人の参加費（会計の初期値）',guestFee(),'number',{required:true,min:0,max:1000000})+field('main_opening','メイン開始残高',data.main_opening,'number',{required:true})+field('points_start','ポイント制の開始日（空欄で停止）',data.points_start||'','date')+'<p class="hint wide">開始日以降のメイン予定で「出席」と回答するとポイントを1つ使います。</p>';}
  if(type==='answer'||type==='guest'){edit.hasPlate=!!(v.has_vehicle_plate||v.vehicle_plate||(type==='answer'&&(extra.mid===data.me?.id?data.me:data.members.find(m=>m.id===extra.mid))?.has_vehicle_plate));if(!admin)html+='<p class="hint wide">保存済みのナンバーは管理者のみ閲覧できます。'+(edit.hasPlate?'番号欄を空欄にすると登録済みの番号を使用します。変更する場合だけ入力してください。':'車・バイクを利用する場合はナンバー全体を入力してください。')+'</p>';}
  if(type==='answer'){const ev=data.events.find(e=>e.id===extra.ev);html=`<p class="wide">${esc(dateLabel(ev.event_date))} ${esc(ev.place)}<br><strong>まだ保存されていません。「確定する」で反映します。</strong></p>`+html;}
  document.querySelector('#edit-form button[type="submit"]').textContent=type==='answer'?'確定する':'保存する';
  fields.innerHTML=`<h2>${esc(title)}</h2>${html}${data.me?'':field('input_actor','入力する人（履歴用）',actor,'text',{required:true,maxlength:80,wide:true})}`;document.getElementById('form-error').textContent='';dialog.showModal();syncPlate();
 }
 async function load(){data=await DB.rpc('team_home',{p_key:key,p_admin:admin},!key);squad='main';selected=data.me?.id||'';if(data.me)actor=data.me.name;render();}
 async function write(action,payload){
  if(busy)return false;
  if(!actor.trim()){toast('画面上部の「入力する人」に名前を入れてください',true);dialog.close();document.getElementById('actor')?.focus();return false;}
  busy=true;document.querySelectorAll('button').forEach(b=>b.disabled=true);
  try{data=await DB.rpc('team_write',{p_key:key,p_admin:admin,p_version:data.version,p_actor:actor,p_action:action,p_data:payload},!key);selected=data.me?.id||'';dialog.close();render();toast('保存しました');return true;}
  catch(e){const message=e.message||'保存できませんでした';toast(message,true);document.getElementById('form-error').textContent=message;if(message.includes('他の人の変更')){dialog.close();try{await load();}catch(refreshError){toast(refreshError.message,true);}}return false;}
  finally{busy=false;document.querySelectorAll('button').forEach(b=>b.disabled=false);}
 }
 async function pointsWrite(action,payload,done){
  if(busy)return false;busy=true;document.querySelectorAll('button').forEach(b=>b.disabled=true);
  try{data=await DB.rpc('team_points',{p_key:key,p_admin:admin,p_version:data.version,p_actor:actor,p_action:action,p_data:payload},!key);selected=data.me?.id||'';if(dialog.open)dialog.close();render();toast(done);return true;}
  catch(e){const message=e.message||'保存できませんでした';toast(message,true);document.getElementById('form-error').textContent=message;if(message.includes('他の人の変更')){if(dialog.open)dialog.close();try{await load();}catch(refreshError){toast(refreshError.message,true);}}return false;}
  finally{busy=false;document.querySelectorAll('button').forEach(b=>b.disabled=false);}
 }
 async function deleteGuest(id){
  if(busy)return false;
  busy=true;document.querySelectorAll('button').forEach(b=>b.disabled=true);
  try{data=await DB.rpc('team_delete_guest',{p_key:key,p_admin:admin,p_version:data.version,p_actor:actor,p_id:id},!key);selected=data.me?.id||'';render();toast('助っ人を削除しました');return true;}
  catch(err){toast(err.message,true);await load().catch(()=>{});return false;}
  finally{busy=false;}
 }
 document.addEventListener('change',e=>{
  if(edit?.type==='event'&&e.target.closest('#edit-form')){const form=document.getElementById('edit-form');
   if(e.target.name==='place_preset'){form.elements.place.value=e.target.value;}
   if(e.target.name==='time_preset'){const [start='',end='']=e.target.value.split('|');form.elements.start_time.value=start;form.elements.end_time.value=end;}
   if(e.target.name==='place')form.elements.place_preset.value='';
   if(['start_time','end_time'].includes(e.target.name))form.elements.time_preset.value='';
  }
  if(edit?.type==='ledger'&&e.target.closest('#edit-form')){const f=document.getElementById('edit-form').elements;
   if(e.target.name==='event_id'&&e.target.value){const ev=data.events.find(x=>x.id===e.target.value);if(ev){const c=M.count(data,ev);f.entry_date.value=ev.event_date;if(!f.description.value.trim())f.description.value=(ev.place||'練習')+'（'+dateLabel(ev.event_date)+'）';f.member_people.value=ev.points_target===false?0:c.yes;f.people.value=c.guests;f.fee.value=guestFee();f.income.value='';}}
   if(e.target.name==='refund_member_id'&&e.target.value){const m=data.members.find(x=>x.id===e.target.value),rest=Math.max(0,data.points?.[e.target.value]?.remaining??0);f.expense.value=rest*(data.finance?.point_value||0);f.income.value='';f.fee.value=0;f.people.value=0;if(f.member_people)f.member_people.value=0;if(f.charge_member_id)f.charge_member_id.value='';if(!f.description.value.trim()&&m)f.description.value='退会返金（'+m.name+'）';toast(m?.name+'さんの残りポイント '+rest+' × '+money(data.finance?.point_value||0)+' を支出に入れました');}
  }
  if(e.target.classList?.contains('role-pick')){const m=data.members.find(x=>x.id===e.target.dataset.id),role=e.target.value,label={member:'一般',treasurer:'会計係',admin:'管理者'}[role];
   const note={member:'管理画面と会計の編集ができなくなります。',treasurer:'自分の画面の「会計」タブから、会計の記録・修正・削除と、ポイント追加申請の処理ができます（出欠・予定・名簿・設定は変更できません）。',admin:'会計・車のナンバーの閲覧、全員の出欠・予定・名簿・設定の編集、他のメンバーの権限変更ができます。'}[role];
   if(m&&confirm(m.name+'さんの権限を「'+label+'」にしますか？\n'+note))write('set_role',{id:m.id,role});else render();return;}
  if(e.target.classList?.contains('point-pick')){if(e.target.checked)pointPick.add(e.target.dataset.id);else pointPick.delete(e.target.dataset.id);return;}
  if(e.target.id==='actor'){actor=e.target.value.trim();put('actor',actor);}
  if(e.target.closest('#edit-form')){if(edit.type==='guest'&&e.target.checked&&['car','uses_bicycle'].includes(e.target.name)){const other=document.querySelector(`#edit-form [name="${e.target.name==='car'?'uses_bicycle':'car'}"]`);if(other)other.checked=false;}syncPlate();}
  if(e.target.id==='year'){const y=Number(e.target.value);if(y>=2000&&y<=2100){year=y;render();}}
 });
 document.addEventListener('submit',async e=>{
  if(e.target.id==='signup-form'){e.preventDefault();if(busy)return;busy=true;const f=new FormData(e.target);const submit=e.target.querySelector('button');submit.disabled=true;
   try{const r=await DB.rpc('join_main',{p_code:String(f.get('code')),p_name:String(f.get('name'))},true);if(!r.ok)throw new Error(r.error);await load();toast('メンバー登録しました');}catch(err){toast(err.message,true);}finally{busy=false;submit.disabled=false;}return;}

  if(e.target.id==='gate-form'){e.preventDefault();const val=new FormData(e.target).get('link').trim();try{const u=new URL(val,location.origin);if(u.origin!==location.origin)throw new Error();const hash=new URLSearchParams(u.hash.slice(1));const k=hash.get('team');if(!/^[a-f0-9]{32}$/.test(k||''))throw new Error();location.hash='team='+k;location.reload();}catch{toast('LINEに届いた、このアプリの共有リンクを貼り付けてください',true);}return;}
  if(e.target.id!=='edit-form')return;e.preventDefault();if(!edit)return;
  const p=Object.fromEntries(new FormData(e.target));for(const el of e.target.querySelectorAll('input[type=checkbox]'))p[el.name]=el.checked;
  actor=data.me?.name||String(p.input_actor||'').trim();put('actor',actor);delete p.input_actor;
  if(edit.type==='point-charge'){await pointsWrite('charge',{member_id:edit.mid,amount:Number(p.amount),ledger:p.ledger===true,request_id:edit.request||null},'チャージしました');return;}
  if(edit.type==='point-adjust'){if(Number(p.delta)<0&&!confirm('ポイントを減らします。よろしいですか？'))return;if(await pointsWrite('adjust',{member_ids:[...pointPick],delta:Number(p.delta),reason:p.reason},'ポイントを更新しました'))pointPick.clear(),render();return;}
  if(edit.type==='point-request'){await pointsWrite('request',{amount:Number(p.amount)},'追加申請しました。会計係の確認をお待ちください');return;}
  if(edit.type==='registration-code'){if(busy)return;busy=true;try{data=await DB.rpc('admin_registration_code',{p_admin:key,p_code:p.code},!key);dialog.close();render();toast('参加コードを変更しました');}catch(err){document.getElementById('form-error').textContent=err.message;}finally{busy=false;}return;}
  if(edit.id)p.id=edit.id;p.squad=squad;delete p.place_preset;delete p.time_preset;const shareAfterSave=p.share_after_save===true;delete p.share_after_save;const beforeEventIds=edit.type==='event'?new Set(data.events.map(x=>x.id)):null;
  if(edit.type==='answer'){p.member_id=edit.mid;p.event_id=edit.ev;p.uses_bicycle=p.car==='bicycle';if(p.uses_bicycle)p.car='no';}
  if(edit.type==='guest')p.event_id=edit.ev;
  if(edit.type==='ledger'&&edit.request)p.point_request_id=edit.request;
  if(edit.type==='settings'){p.junior_fee=data.junior_fee;p.junior_opening=data.junior_opening;p.bib_guide=data.bib_guide;}
  const saved=await write(edit.type,p);if(saved&&shareAfterSave){const created=data.events.find(x=>!beforeEventIds.has(x.id));if(created)openShare(created);}
 });
 document.addEventListener('click',async e=>{
  const b=e.target.closest('[data-action]');if(!b||busy)return;const a=b.dataset.action,id=b.dataset.id;
  try{
   if(a==='close'){dialog.close();return;}
   if(a==='refresh'){await load();toast('最新の状態に更新しました');return;}
   if(a==='manage'){location.hash='manage';return;}
   if(a==='my-page'){location.hash='';return;}
   if(a==='share-event'){const e=data.events.find(x=>x.id===id);if(e)openShare(e);return;}
   if(a==='copy-event'){const e=data.events.find(x=>x.id===id);if(e){try{await navigator.clipboard.writeText(M.shareEvent(e,data.team,location.origin,location.pathname).url);toast('イベントのリンクをコピーしました');}catch{toast('コピーできませんでした。共有内容のURLを選択してコピーしてください',true);}}return;}
   if(a==='signin'){Auth.signIn(null);return;}
   if(a==='logout'){if(!key)await Auth.signOut();location.href='./team.html';return;}
   if(a==='copy-main-link'){await navigator.clipboard.writeText(location.origin+location.pathname);toast('メンバー用URLをコピーしました');return;}
   if(a==='tab'){if(b.dataset.tab==='notices'||(b.dataset.tab==='ledger'&&!admin&&!data.finance))return;tab=b.dataset.tab;eventId='';render();return;}
   if(a.startsWith('calendar-')){if(a==='calendar-today')calendarMonth=M.today().slice(0,7);else{const [y,m]=calendarMonth.split('-').map(Number);calendarMonth=new Date(Date.UTC(y,m-1+(a==='calendar-next'?1:-1),1)).toISOString().slice(0,7);}render();return;}
   if(a==='past'){past=!past;render();return;}
   if(a==='open-event'){eventId=id;render();window.scrollTo({top:0,left:0,behavior:'instant'});return;}
   if(a==='event-back'){eventId='';render();return;}
   if(a==='quick'||a==='quick-car'){const mid=data.me?.id||b.dataset.mid||selected,old=answer(b.dataset.ev,mid)||{};
    openForm('answer',{...old,status:a==='quick'?b.dataset.status:'yes',uses_bicycle:a==='quick-car'?b.dataset.car==='bicycle':!!old.uses_bicycle,car:a==='quick-car'?(b.dataset.car==='bicycle'?'no':b.dataset.car):old.car||''},{ev:b.dataset.ev,mid});return;}
   if(a==='grant-admin'){
    if(!admin)return;const m=data.members.find(x=>x.id===id);if(!m||!m.active||m.squad!=='main'||!m.email||m.is_admin)return;
    if(confirm(m.name+'さんに管理者権限を付与しますか？\n会計・車のナンバーの閲覧、全員の出欠・予定・名簿の編集、他のメンバーへの管理者権限付与が可能になります。'))await write('grant_admin',{id:m.id});return;
   }
   if(a==='point-charge'){if(!admin)return;const m=data.members.find(x=>x.id===id);if(m)openForm('point-charge',{},{mid:m.id,request:b.dataset.request||''});return;}
   if(a==='point-adjust'){if(!admin)return;for(const x of [...pointPick])if(!data.members.some(m=>m.id===x&&m.active&&m.squad==='main'))pointPick.delete(x);if(!pointPick.size){toast('名簿の「選択」欄でメンバーをチェックしてください',true);return;}openForm('point-adjust');return;}
   if(a==='point-request'){openForm('point-request');return;}
   if(a==='point-request-cancel'){{const staff=(admin||data.can_treasurer)&&!(data.my_point_requests||[]).some(r=>r.id===id);if(confirm(staff?'この追加申請を却下しますか？（ポイントは付与されません）':'追加申請を取り消しますか？'))await pointsWrite('cancel_request',{id},staff?'申請を却下しました':'申請を取り消しました');}return;}
   if(a==='member-new')openForm('member');
   if(a==='member-edit')openForm('member',data.members.find(m=>m.id===id));
   if(a==='member-number-sort'){memberNumberDesc=!memberNumberDesc;render();return;}
   if(a==='archive'&&confirm(b.dataset.active==='true'?'このメンバーを名簿に戻しますか？':'このメンバーを削除しますか？ログインと今後の出欠対象から外れます。過去の記録は保持され、管理者は元に戻せます。'))await write('archive_member',{id,active:b.dataset.active==='true'});
   if(a==='delete-member'){if(!admin)return;const m=data.members.find(x=>x.id===id);if(!m||m.active)return;const entered=prompt('完全削除すると過去の出欠も消え、元に戻せません。続けるにはメンバー名「'+m.name+'」を入力してください。','');if(entered===m.name)await write('delete_member',{id:m.id});else if(entered!==null)toast('名前が一致しないため削除しませんでした',true);}
   if(a==='event-new')openForm('event');
   if(a==='event-edit'||a==='event-copy')openForm('event',data.events.find(x=>x.id===id),{copy:a==='event-copy'});
   if(a==='answer'){const ev=data.events.find(x=>x.id===b.dataset.ev);if(!canAnswer(ev)){toast('終了した予定の出欠は変更できません。修正は管理者に依頼してください',true);return;}const days=ev?Math.ceil((new Date(ev.event_date+'T00:00:00+09:00')-new Date(M.today()+'T00:00:00+09:00'))/86400000):99;if(days>=0&&days<=14&&!confirm('開催日まで2週間以内です。変更内容をチームLINEにもコメントしてください。出欠入力を続けますか？'))return;openForm('answer',answer(b.dataset.ev,b.dataset.mid)||{},{ev:b.dataset.ev,mid:b.dataset.mid});}
   if(a==='guest-new')openForm('guest',{}, {ev:b.dataset.ev});
   if(a==='guest-edit')openForm('guest',data.guests.find(x=>x.id===id));
   if(a==='delete-guest'&&confirm('この助っ人を削除します。元に戻せません。'))await deleteGuest(id);
   if(a==='ledger-new')openForm('ledger');
   if(a==='ledger-charge'){if(!canLedger())return;const m=data.members.find(x=>x.id===id),r=(data.point_requests||[]).find(x=>x.id===b.dataset.request);if(m&&r)openForm('ledger',{description:'チャージ（'+m.name+'）',expense:0,fee:0,people:0,income:r.amount,charge_member_id:m.id},{request:r.id});return;}
   if(a==='ledger-edit')openForm('ledger',data.ledger.find(x=>x.id===id));
   if(a==='bib-new')openForm('bib');
   if(a==='bib-edit')openForm('bib',data.bibs.find(x=>x.id===id));
   if(a==='export-event'){if(!admin)return;await load();const ev=data.events.find(x=>x.id===id);if(!ev)throw new Error('予定が見つかりません');const cars=M.count(data,ev).cars;if(cars>=16&&!confirm('車が'+cars+'台います（16台以上）。ファイルを出力しますか？'))return;const file=AttendanceExport.create(data,ev);if(file.warnings.length&&!confirm('車・バイクの予定やナンバーに未入力があります。未入力の旨を記載して出力しますか？\n'+file.warnings.join('\n')))return;AttendanceExport.download(file);toast(file.count+'名のExcelを出力しました');return;}
   if(a==='export-names'){await load();const ev=data.events.find(x=>x.id===id);if(!ev)throw new Error('予定が見つかりません');const file=AttendanceExport.createNames(data,ev);AttendanceExport.download(file);toast(file.count+'名の名前リストを出力しました');return;}
   if(a==='registration-code')openForm('registration-code');
   if(a==='settings-edit')openForm('settings');
   if(a==='delete-event'&&confirm('この予定と関連する出欠・助っ人を削除します。元に戻せません。')){await write('delete_event',{id});eventId='';render();}
   if(a==='delete-ledger'&&confirm('この会計記録を削除します。残高も再計算されます。'))await write('delete_ledger',{id});
   if(a==='undo'&&confirm('この出欠変更を取り消して、直前の回答に戻しますか？'))await write('undo_answer',{history_id:b.dataset.history});
   if(a==='copy-link'){const token=await DB.rpc('admin_shared_link',{p_admin:key});await navigator.clipboard.writeText(location.origin+location.pathname+'#team='+token);toast('共有リンクをコピーしました。チームLINEに貼り付けてください');}
   if(a==='rotate'&&confirm('古い共有リンクを無効にします。新しいリンクの配り直しが必要です。'))await write('rotate_link',{});
  }catch(err){toast(err.message||'操作できませんでした',true);}
 });
 document.addEventListener('keydown',e=>{if((e.key==='Enter'||e.key===' ')&&e.target.matches('.schedule-event')){e.preventDefault();e.target.click();}});
 async function start(){
  const authResult=Auth.absorbRedirect();
  if(authResult.error){gate(authResult.error);return;}
  const params=new URLSearchParams(location.hash.slice(1));
  if(params.has('team')){gate('ジュニアは今回の対象外です。メインはGoogleでログインしてください。');return;}
  admin=params.has('admin')||params.has('manage');key=params.get('admin')||'';
  if(key)document.querySelector('.brand').href=location.pathname+location.hash;
  if(!DB.ready()){gate('接続設定がありません。管理者が接続設定を確認してください。');return;}
  if((key&&!/^[a-f0-9]{32}$/.test(key))||(!key&&!Auth.loggedIn())){gate();return;}
  try{await load();year=M.yearFor(M.today(),data.year_start_month);}catch(e){gate(e.message);}
 }
 window.addEventListener('hashchange',()=>location.reload());
 start();
})();
