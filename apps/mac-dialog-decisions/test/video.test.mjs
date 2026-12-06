import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
const exec=promisify(execFile);

// The real panel with a real AVPlayer: wide window, sound on, stopped at open,
// Space plays and pauses outside the comment field, local path not in the body.
test('video decision opens wide with sound, stopped, and Space toggles playback',async t=>{
 const root=await fs.mkdtemp(path.join(os.tmpdir(),'ikesu-video-panel-'));
 t.after(()=>fs.rm(root,{recursive:true,force:true}));
 const video=path.join(root,'試験 動画.mp4');
 await exec('taskpolicy',['-b','ffmpeg','-hide_banner','-loglevel','error','-f','lavfi','-i','testsrc=s=320x180:r=10','-f','lavfi','-i','anullsrc=r=44100:cl=mono','-t','5','-c:v','libx264','-pix_fmt','yuv420p','-c:a','aac','-shortest','-y',video],{timeout:60000});
 const dir=path.resolve('apps/mac-dialog-decisions'), bin=path.join(root,'check');
 await exec('swiftc',['dialog.swift','host.swift','preview.swift','unicode-width.swift','test/video/main.swift'].map(f=>path.join(dir,f)).concat(['-o',bin]),{timeout:60000});
 const args=[root,video];
 if(process.env.IKESU_VIDEO_EVIDENCE) args.push(process.env.IKESU_VIDEO_EVIDENCE);
 const result=await exec(bin,args,{timeout:30000});
 assert.match(result.stdout,/VIDEO_PANEL_PASS/);
 t.diagnostic(result.stdout.split('\n').find(line=>line.startsWith('VIDEO_PANEL_PASS')));
});
