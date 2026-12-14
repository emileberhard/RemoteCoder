import assert from 'node:assert/strict';
import {Database} from 'bun:sqlite';
import {appendFile, mkdir, readFile, writeFile} from 'node:fs/promises';
import {join} from 'node:path';
import {IsolatedGateway} from './isolated-gateway.mjs';

const [binary] = process.argv.slice(2);
const lab = await IsolatedGateway.create(binary);
let failure;
try {
  const home = lab.path('.claude');
  const project = join(home,'projects','fixture');
  await mkdir(project,{recursive:true});
  const root='11111111-2222-4333-8444-555555555555';
  const records=[
    {type:'user',sessionId:root,uuid:'prompt',cwd:lab.root,timestamp:'2026-11-01T10:00:00Z',message:{role:'user',content:'Drawer jitters'}},
    {type:'assistant',sessionId:root,uuid:'answer',timestamp:'2026-11-01T10:00:01Z',message:{id:'answer',role:'assistant',content:[{type:'text',text:'Fix the flicker in Malmö'},{type:'tool_use',id:'spawn-child',name:'Agent',input:{prompt:'Inspect the child'}}]}},
    {type:'user',sessionId:root,uuid:'agent-result',toolUseResult:{agentId:'child'},message:{content:[{type:'tool_result',tool_use_id:'spawn-child',content:'Done'}]}},
  ];
  await writeFile(join(project,`${root}.jsonl`),records.map(v=>JSON.stringify(v)+'\n').join(''));
  const nativeChild=join(project,root,'subagents','agent-child.jsonl');
  await mkdir(join(project,root,'subagents'),{recursive:true});
  await writeFile(nativeChild,JSON.stringify({type:'assistant',sessionId:root,uuid:'child-answer',message:{role:'assistant',content:[{type:'text',text:'ClaudeNativeChildNeedle'}]}})+'\n');
  const codexThread='22222222-3333-4444-8555-666666666666';
  const codexNeedle='GatewayNativeLocateFixture';
  const delegatedChild='33333333-4444-4555-8666-777777777777';
  const delegatedNeedle='CodexDelegatedChildNeedle';
  const codexAt='2026-11-01T10:00:00.000Z';
  const codexEvent=(type,payload)=>({timestamp:codexAt,type:'event_msg',payload:{type,...payload}});
  const codexUser=(thread,turn,id,text)=>codexEvent('item_completed',{thread_id:thread,turn_id:turn,item:{type:'UserMessage',id,content:[{type:'text',text,text_elements:[]}]},started_at_ms:Date.parse(codexAt),completed_at_ms:Date.parse(codexAt)});
  const codexSessions=join(lab.nativeDefault,'sessions','2026','11','01');
  await mkdir(codexSessions,{recursive:true});
  const rollout=[
    {timestamp:codexAt,type:'session_meta',payload:{id:codexThread,session_id:codexThread,timestamp:codexAt,cwd:lab.root,originator:'codex_cli_rs',cli_version:'0.0.0',source:'cli',model_provider:'openai',history_mode:'paginated'}},
    codexEvent('task_started',{turn_id:'fixture-turn-1',model_context_window:8192}),
    codexUser(codexThread,'fixture-turn-1','item-1',codexNeedle),
    codexEvent('task_complete',{turn_id:'fixture-turn-1',last_agent_message:null}),
    codexEvent('task_started',{turn_id:'fixture-turn-2',model_context_window:8192}),
    codexUser(codexThread,'fixture-turn-2','item-2','The second turn follows.'),
    codexEvent('task_complete',{turn_id:'fixture-turn-2',last_agent_message:null}),
  ];
  await writeFile(join(codexSessions,`rollout-2026-11-01T10-00-00-${codexThread}.jsonl`),rollout.map((row,ordinal)=>JSON.stringify({...row,ordinal})+'\n').join(''),{mode:0o600});
  const childRollout=join(codexSessions,`rollout-2026-11-01T10-00-00-${delegatedChild}.jsonl`);
  const childRecords=[
    {...rollout[0],payload:{...rollout[0].payload,id:delegatedChild,session_id:delegatedChild}},
    codexEvent('task_started',{turn_id:'delegated-turn',model_context_window:8192}),
    codexUser(delegatedChild,'delegated-turn','item-1',delegatedNeedle),
    codexEvent('task_complete',{turn_id:'delegated-turn',last_agent_message:null}),
  ];
  await writeFile(childRollout,childRecords.map((row,ordinal)=>JSON.stringify({...row,ordinal})+'\n').join(''),{mode:0o600});
  const provider = lab.path('meaning.sh');
  await writeFile(provider,`cat >/dev/null\nprintf '%s' '${JSON.stringify({conversations:[{sessionId:'unknown',provider:'claude',excerpt:'omit'},{sessionId:root,provider:'claude',excerpt:'Drawer reveal stutter'}]})}'\n`);
  const config=lab.path('meaning.json');
  await writeFile(config,JSON.stringify({command:'/bin/sh',args:[provider]}));
  const owner='44444444-5555-4666-8777-888888888888';
  await lab.writeGatewayEnv([`RC_CODEX_GATEWAY_CONVERSATION_SEARCH_OWNER_ID=${owner}`,'RC_CLAUDE_ENABLED=false',`RC_CLAUDE_HOME=${home}`,`RC_CODEX_GATEWAY_CONVERSATION_SEARCH_PROVIDER_FILE=${config}`]);
  await lab.start();
  const {ws,rpc}=await lab.connect();
  const info=await rpc('host/info',{});
  const cluster=await rpc('cluster/list',{protocol:1});
  assert.equal(info.result.hostId,cluster.result.self.hostId);
  assert.equal(info.result.conversationSearchOwnerId,owner);
  assert.equal(info.result.claudeItemFork,true);
  assert.equal(info.result.conversationSearch,true);
  assert.equal(info.result.conversationSearchByMeaning,true);
  let result;
  await lab.waitFor(async()=>{
    result=await rpc('sessions/conversations/search',{query:'drawer flick',limit:30});
    return result.result?.conversations?.length===1;
  },30);
  assert.equal(result.result.conversations[0].threadId,`claude_${root}`);
  assert.equal(result.result.conversations[0].hostId,info.result.hostId);
  const hit=result.result.conversations[0].hit;
  assert.ok(hit?.excerpt.includes('flicker'));
  const located=await rpc('sessions/locate',{itemKey:hit.itemKey});
  assert.equal(located.result.threadId,`claude_${root}`);
  assert.equal(located.result.itemId,'answer#0');
  assert.ok(located.result.turnId && located.result.turnsCursor && located.result.itemsCursor);
  const items=await rpc('thread/items/list',{threadId:located.result.threadId,cursor:located.result.itemsCursor,sortDirection:'asc',limit:1});
  assert.equal(items.result.data[0].item.id,located.result.itemId);
  const page=await rpc('thread/turns/list',{threadId:located.result.threadId,cursor:located.result.turnsCursor,sortDirection:'asc',itemsView:'full',limit:1});
  assert.equal(page.result.data[0].id,located.result.turnId);
  assert.ok(JSON.stringify(page.result).includes(located.result.itemId));
  const native=await lab.waitFor(async()=>{
    const reply=await rpc('sessions/conversations/search',{query:'ClaudeNativeChildNeedle',limit:30});
    return reply.result?.conversations[0];
  },30);
  const nativeHit=native.hit;
  const nativeLocated=(await rpc('sessions/locate',{itemKey:nativeHit.itemKey})).result;
  assert.equal(native.threadId,`claude_${root}`);
  assert.equal(nativeHit.agentThreadId,null);
  assert.equal(nativeLocated.threadId,nativeHit.agentThreadId??native.threadId);
  assert.equal(nativeLocated.itemId,'spawn-child');
  const codex=await lab.waitFor(async()=>{
    const reply=await rpc('sessions/conversations/search',{query:codexNeedle,limit:30});
    const conversation=reply.result?.conversations[0];
    return conversation?.threadId===codexThread&&conversation;
  },30);
  const codexLocated=await rpc('sessions/locate',{itemKey:codex.hit.itemKey});
  assert.equal(codexLocated.result.threadId,codexThread);
  assert.equal(codexLocated.result.turnId,'fixture-turn-1');
  assert.ok(codexLocated.result.turnsCursor&&codexLocated.result.itemsCursor&&codexLocated.result.itemId);
  const codexItems=await rpc('thread/items/list',{threadId:codexThread,cursor:codexLocated.result.itemsCursor,sortDirection:'asc',limit:10});
  assert.equal(codexItems.result.data[0].item.id,codexLocated.result.itemId);
  assert.ok(codexItems.result.data.some(row=>row.turnId==='fixture-turn-2'));
  await lab.waitFor(async()=>{
    const reply=await rpc('sessions/conversations/search',{query:delegatedNeedle,limit:30});
    return reply.result?.conversations[0]?.threadId===delegatedChild;
  },30);
  const catalog=new Database(lab.path('.remote-coder/sessions/v1/catalog.sqlite3'));
  try {
    catalog.exec('PRAGMA busy_timeout=1000');
    const update=catalog.run('UPDATE session SET delegated_parent_known=1,delegated_parent_session_key=?1 WHERE thread_id=?2',[codex.sessionKey,delegatedChild]);
    assert.equal(update.changes,1);
  } finally { catalog.close(); }
  await appendFile(childRollout,'\n');
  const delegated=await lab.waitFor(async()=>{
    const reply=await rpc('sessions/conversations/search',{query:delegatedNeedle,limit:30});
    const conversation=reply.result?.conversations[0];
    return conversation?.threadId===codexThread&&conversation;
  },30);
  const delegatedHit=delegated.hit;
  const delegatedLocated=(await rpc('sessions/locate',{itemKey:delegatedHit.itemKey})).result;
  assert.equal(delegatedHit.agentThreadId,delegatedChild);
  assert.equal(delegatedLocated.threadId,delegatedHit.agentThreadId??delegated.threadId);
  assert.equal(delegatedLocated.turnId,'delegated-turn');
  const folded=await rpc('sessions/conversations/search',{query:'malmo',limit:30});
  assert.equal(folded.result.conversations.length,1);
  const meaning=await rpc('sessions/conversations/searchByMeaning',{query:'the sidebar has a stutter when it is being revealed',limit:20});
  assert.equal(meaning.result.conversations.length,1);
  assert.equal(meaning.result.conversations[0].threadId,`claude_${root}`);
  assert.equal(meaning.result.conversations[0].excerpt,'Drawer reveal stutter');
  for(const params of [{query:'',limit:30},{query:'drawer',limit:0},{query:'drawer',limit:30,extra:true}]) {
    assert.equal((await rpc('sessions/conversations/search',params)).error.code,-32602);
  }
  const pidFile=lab.path('meaning.pid');
  await writeFile(provider,`cat >/dev/null\necho $$ > '${pidFile}'\nsleep 30\n`);
  let resolveCancelled;
  const cancelled=new Promise(resolve=>{resolveCancelled=resolve;});
  const listener=event=>{const message=JSON.parse(String(event.data));if(message.id==='meaning-cancel')resolveCancelled(message);};
  ws.addEventListener('message',listener);
  ws.send(JSON.stringify({id:'meaning-cancel',method:'sessions/conversations/searchByMeaning',params:{query:'cancel this provider',limit:20}}));
  let pid;
  await lab.waitFor(async()=>{try{pid=Number((await readFile(pidFile,'utf8')).trim());return pid>0;}catch{return false;}},10);
  ws.send(JSON.stringify({method:'$/cancelRequest',params:{id:'meaning-cancel'}}));
  assert.equal((await lab.within(cancelled,3000,'Meaning cancellation did not answer')).error.data.kind,'requestCancelled');
  await lab.waitFor(async()=>{try{process.kill(pid,0);return false;}catch{return true;}},3);
  ws.removeEventListener('message',listener);
  console.log(JSON.stringify({ok:true,search:true,diacritics:true,locate:located.result,codexLocate:codexLocated.result,nativeChildLocate:nativeLocated,delegatedChildLocate:delegatedLocated,meaning:true}));
} catch(error) {failure=error;}
finally {
  try {await lab.stop();} catch(error) {failure??=error;await lab.forceStop();}
  await lab.stopNativeDaemon(lab.nativeDefault);
  await lab.router?.stop(true);
  if(!failure)await lab.removeRoot();
  else console.error(`Retained isolated evidence: ${lab.root}`);
}
if(failure)throw failure;
