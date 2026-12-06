import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {RichService} from '../rich-service.mjs';
import {RICH_LIMITS} from '../rich.mjs';
const exec=promisify(execFile);
const html='<!doctype html><html><head><meta charset="utf-8"><title>試験</title></head><body style="margin:0;background:#fff;color:#111;font:16px sans-serif"><h1 style="padding:24px">資料の見出し</h1><p id="mark" style="padding:0 24px">script did not run</p><a id="out" href="https://example.com/next" style="padding:24px">外の頁</a><fieldset><legend>案</legend><label><input type="radio" name="plan" id="a" value="a">案A 明るい夜</label><label><input type="radio" name="plan" id="b" value="b">案B 暗い夜</label></fieldset><label><input type="checkbox" id="flag">旗を減らす</label><label>色 <select id="color"><option>藍</option><option>茶</option></select></label><button id="card" data-ikesu-label="3枚目のサムネイル" aria-pressed="false" onclick="this.setAttribute(\'aria-pressed\',this.getAttribute(\'aria-pressed\')===\'true\'?\'false\':\'true\')">3</button><p id="quote">夜の藍色が水に見える</p><div style="height:3000px"></div><script>document.getElementById("mark").textContent="script ran"</script></body></html>';

test('a local page is copied privately and published for the panel; size limit, FIFO and symlink are refused',async t=>{
 const root=await fs.mkdtemp(path.join(os.tmpdir(),'dialog-page-'));t.after(()=>fs.rm(root,{recursive:true,force:true}));
 const service=new RichService({stateDir:root});
 const source=path.join(root,'確認 資料.html');await fs.writeFile(source,html);
 const published=[],lifetime=new AbortController();
 await service.load({body:'HTML: '+source},'local',lifetime.signal,message=>published.push(message));
 const page=published.find(message=>message.status==='rich_page');
 assert.ok(page);assert.equal(page.source,source);assert.match(page.path,/rich-cache\/[^/]+\.html$/);
 assert.equal(await fs.readFile(page.path,'utf8'),html);assert.equal((await fs.stat(page.path)).mode&0o777,0o600);
 const big=path.join(root,'big.html');const file=await fs.open(big,'w');await file.truncate(RICH_LIMITS.attachmentBytes+1);await file.close();
 const link=path.join(root,'link.html');await fs.symlink(source,link);
 const refused=[];
 await service.load({body:big+'\n'+link},'local',lifetime.signal,message=>refused.push(message));
 assert.deepEqual(refused.map(message=>message.status),['rich_error','rich_error']);
 assert.ok(refused.every(message=>/ページを表示できません/.test(message.message)));
 lifetime.abort();
 const deadline=Date.now()+2000;while(await fs.stat(page.path).then(()=>true,()=>false)){assert.ok(Date.now()<deadline);await new Promise(resolve=>setTimeout(resolve,5));}
});

// The real panel with a real WKWebView.
test('page decision opens wide, shows the page inside the panel and sends what was chosen in it',async t=>{
 const root=await fs.mkdtemp(path.join(os.tmpdir(),'ikesu-page-panel-'));
 t.after(()=>fs.rm(root,{recursive:true,force:true}));
 const source=path.join(root,'確認 資料.html'), cached=path.join(root,'cache.html');
 await fs.writeFile(source,html);await fs.writeFile(cached,html,{mode:0o600});
 const dir=path.resolve('apps/mac-dialog-decisions'), bin=path.join(root,'check');
 await exec('swiftc',['dialog.swift','host.swift','preview.swift','unicode-width.swift','test/page/main.swift'].map(f=>path.join(dir,f)).concat(['-o',bin]),{timeout:120000});
 const args=[root,cached,source];
 if(process.env.IKESU_PAGE_EVIDENCE) args.push(process.env.IKESU_PAGE_EVIDENCE);
 const result=await exec(bin,args,{timeout:60000});
 assert.match(result.stdout,/PAGE_PANEL_PASS/);
 t.diagnostic(result.stdout.split('\n').find(line=>line.startsWith('PAGE_PANEL_PASS')));
});
