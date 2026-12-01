from __future__ import annotations

import hmac
import codecs
import selectors
import base64
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
import ipaddress
import shutil
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

SCRIPT = Path(sys.argv[1]).resolve()
HOST = sys.argv[2]
PORT = int(sys.argv[3])
PASSWORD_FILE = SCRIPT.parent / "password.txt"
try:
    PASSWORD = PASSWORD_FILE.read_text(encoding="utf-8").splitlines()[0].strip()
except FileNotFoundError:
    PASSWORD = ""
except Exception as exc:
    print(f"Cannot read {PASSWORD_FILE}; refusing to start the web server: {exc}", file=sys.stderr)
    sys.exit(2)
NETWORK = sys.argv[4] == "1" or HOST in ("0.0.0.0", "::")
JOBS = {}
JOBS_LOCK = threading.Lock()
ACTION_LOCK = threading.Lock()
MAX_BODY = 65_536

HTML = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light"><title>Local RAG Studio</title><style>
:root{color-scheme:light;--bg:#f5f5f7;--surface:#fff;--line:#e5e5e9;--ink:#1d1d1f;--muted:#76777d;--blue:#087cff;--blueSoft:#eaf3ff;--green:#29a879;--amber:#fff5df;--red:#d84848;--shadow:0 8px 28px #202a3a0b;font:14px/1.4 -apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",sans-serif}*{box-sizing:border-box}html,body{width:100%;height:100%;margin:0;overflow:hidden}body{background:var(--bg);color:var(--ink)}button,input,select,textarea{font:inherit}button{height:32px;padding:0 11px;border:1px solid var(--line);border-radius:9px;background:#fff;color:#28292d;cursor:pointer;white-space:nowrap;transition:.15s}button:hover{background:#f4f7fb;border-color:#cbd8e7}button:active{transform:scale(.985)}button:disabled{opacity:.5;cursor:wait}button.primary{background:var(--blue);border-color:var(--blue);color:#fff;font-weight:600}button.primary:hover{background:#0069dc}button.danger{color:var(--red);border-color:#f0d4d4}button.danger:hover{background:#fff0f0}.shell{height:100dvh;display:grid;grid-template-columns:210px minmax(0,1fr)}.sidebar{height:100dvh;padding:18px 11px 12px;background:#f1f1f4;border-right:1px solid #e4e4e8;display:flex;flex-direction:column}.brand{height:46px;display:flex;align-items:center;gap:9px;padding:0 9px 12px}.brandmark{width:28px;height:28px;border-radius:9px;background:linear-gradient(145deg,#65a8ff,#3279eb);display:grid;place-items:center;color:white;font-weight:750;box-shadow:0 3px 8px #2873d533}.brandname{font-weight:650;font-size:13px}.brandmeta{display:block;color:#8b8d93;font-size:9px}.navlabel{padding:13px 9px 6px;color:#999ba1;text-transform:uppercase;letter-spacing:.1em;font-size:9px;font-weight:700}.nav{display:grid;gap:2px}.nav button{height:32px;width:100%;border:0;background:transparent;text-align:left;padding:0 9px;border-radius:8px;color:#55575e;font-size:11px}.nav button:hover{background:#e7e8ec;border-color:transparent}.nav button.active{background:#fff;color:#126fe0;box-shadow:0 1px 3px #0000000d;font-weight:600}.navico{display:inline-grid;place-items:center;width:18px;margin-right:6px;color:#747780;font-style:normal}.nav button.active .navico{color:var(--blue)}.sidefoot{margin-top:auto;border-top:1px solid #e1e2e6;padding:10px 7px 0;font-size:9px;color:#8a8c92;display:grid;gap:7px}.sidefoot button{height:28px;background:transparent;font-size:10px}.main{height:100dvh;min-width:0;min-height:0;display:grid;grid-template-rows:65px auto minmax(0,1fr);padding:0 24px 16px;position:relative}.topbar{display:flex;align-items:center;justify-content:space-between;gap:14px;border-bottom:1px solid #e6e6e9;min-width:0}.kicker{color:#8c8e94;font-size:9px;font-weight:700;letter-spacing:.1em;text-transform:uppercase}.topbar h1{font-size:18px;line-height:1.2;margin:3px 0 0;font-weight:660;letter-spacing:-.03em}.topright{display:flex;align-items:center;gap:7px}.source-chip,.state-chip{height:27px;max-width:270px;display:flex;align-items:center;gap:6px;padding:0 8px;border:1px solid var(--line);border-radius:8px;background:#ffffffb8;color:#6b6d73;font-size:10px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.source-chip b{font-weight:600;color:#3b3d42;overflow:hidden;text-overflow:ellipsis}.state-dot,.logdot{width:7px;height:7px;border-radius:50%;background:var(--green);flex:none}.activity-toggle{height:26px;padding:0 9px;font-size:9px;color:#696b72}.notice{margin:8px 0 0;border:1px solid #f0ddb2;border-radius:8px;background:var(--amber);color:#77500d;padding:7px 9px;font-size:10px}.hidden{display:none!important}.content{min-height:0;min-width:0;overflow:hidden;padding-top:11px}.section{display:none;height:100%;min-height:0}.section.active{display:block}.sectionhead{height:43px;display:flex;justify-content:space-between;align-items:flex-start;gap:10px}.sectionhead h2{font-size:14px;margin:0;font-weight:650}.sectionhead p{font-size:10px;color:var(--muted);margin:2px 0}.surface{background:var(--surface);border:1px solid var(--line);border-radius:12px;box-shadow:var(--shadow);min-width:0;min-height:0;padding:14px}.surface-title{font-size:11px;font-weight:650;margin:0 0 4px}.surface-copy{font-size:9.5px;color:var(--muted);margin:0 0 10px}.overview-layout{height:calc(100% - 43px);display:grid;grid-template-columns:minmax(0,1.1fr) minmax(270px,.9fr);grid-template-rows:minmax(180px,1fr) auto;gap:10px}.source-line{font-size:10px;color:#565960;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;margin:4px 0 11px}.stats{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:7px}.stat{border:1px solid #ececf0;background:#fbfbfc;border-radius:8px;padding:8px;min-width:0}.statlabel{font-size:8px;color:#888a91}.statvalue{font-size:16px;font-weight:650;letter-spacing:-.04em;margin-top:3px}.pathline{font-size:9px;color:#92939a;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;margin-top:auto;padding-top:10px}.flow{display:grid;gap:4px}.flowrow{display:grid;grid-template-columns:19px minmax(0,1fr) auto;align-items:center;gap:7px;padding:5px 0;border-bottom:1px solid #f0f0f2}.flowrow:last-child{border:0}.num{width:18px;height:18px;border-radius:6px;background:var(--blueSoft);color:#2573d6;display:grid;place-items:center;font-size:9px;font-weight:700}.flowtitle{font-size:10px;font-weight:600}.flowdesc{font-size:8.5px;color:#898b91}.flowrow button{height:25px;font-size:9px}.quickbar{grid-column:1/-1;display:flex;align-items:center;gap:6px;flex-wrap:wrap}.quickbar strong{font-size:9px;color:#777980;margin-right:3px}.quickbar button{height:27px;font-size:9px}.footer-hint{font-size:8.5px;color:#8b8d93;line-height:1.4}.workspace-grid{height:calc(100% - 43px);display:grid;grid-template-columns:1.1fr .9fr;grid-template-rows:1fr 1fr;gap:9px}.source-form{display:flex;gap:6px}.field,select,textarea{width:100%;min-width:0;border:1px solid #dedfe4;border-radius:8px;background:#fff;color:#222328;outline:none}.field,select{height:32px;padding:0 9px;font-size:10px}.field:focus,select:focus,textarea:focus{border-color:#78b5ff;box-shadow:0 0 0 3px #1684ff18}.source-form button{flex:none;height:32px;font-size:9px}.pathhint{font-size:8.5px;color:#8b8d93;margin-top:6px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.setup-summary{height:28px;display:flex;align-items:center;gap:6px;margin-bottom:7px}.setup-summary span{font-size:9px;color:#777980}.mini-pill{padding:3px 7px;border:1px solid #e4e5e9;border-radius:20px;background:#fff;font-size:8px;color:#62646a}.setup-layout{height:calc(100% - 78px);display:grid;grid-template-columns:minmax(0,1fr) 225px;gap:9px}.setup-list{display:grid;grid-template-rows:repeat(5,minmax(48px,1fr));height:100%;padding:3px 12px}.setup-item{display:grid;grid-template-columns:28px minmax(0,1fr) 92px 100px;align-items:center;gap:8px;border-bottom:1px solid #eeeef1}.setup-item:last-child{border:0}.setup-icon{width:25px;height:25px;border-radius:8px;display:grid;place-items:center;background:#f0f5fc;color:#377aca;font-size:11px}.setup-title{font-size:10px;font-weight:620}.setup-copy{font-size:8.5px;color:#8a8c92}.status{font-size:8.5px;color:#878990}.status:before{content:'';display:inline-block;width:6px;height:6px;border-radius:50%;background:#c6c8cd;margin-right:5px}.status.ready{color:#218b61}.status.ready:before{background:#39b780}.setup-item button{height:26px;font-size:9px}.setup-side{display:flex;flex-direction:column;justify-content:space-between}.setup-side select{margin-bottom:6px}.setup-side button{width:100%;height:27px;font-size:9px}.setup-note{font-size:8.5px;color:#86888f;line-height:1.45;margin-top:10px}.rag-tabs{height:31px;display:flex;align-items:center;gap:3px;border-bottom:1px solid #e6e6e9;margin-bottom:9px}.rag-tabs button{height:24px;border:0;background:transparent;color:#777980;font-size:9px;padding:0 9px}.rag-tabs button.active{background:#fff;color:#1476e6;box-shadow:0 1px 4px #00000010;font-weight:600}.rag-pane{display:none;height:calc(100% - 83px);min-height:0}.rag-pane.active{display:block}.rag-overview{height:100%;display:grid;grid-template-columns:1fr 1fr;gap:9px}.rag-action-card{display:flex;flex-direction:column;justify-content:center;gap:5px}.rag-action-card h3{font-size:10px;margin:0}.rag-action-card p{font-size:8.5px;color:#85878e;margin:0 0 5px}.compact-actions{display:flex;gap:5px;flex-wrap:wrap}.compact-actions button{height:26px;font-size:9px}.search-card{height:100%;display:grid;grid-template-rows:auto auto minmax(0,1fr);gap:8px}.search-form{display:flex;gap:6px}.search-form .field,.search-form button{height:34px}.search-tip{font-size:8.5px;color:#898b91}.settings-layout{height:100%;display:grid;grid-template-rows:minmax(0,1fr) auto;gap:7px}.settings-layout textarea{height:100%;min-height:0;resize:none;padding:10px;font:9px/1.5 ui-monospace,SFMono-Regular,Consolas,monospace;background:#fcfcfd}.settings-actions{display:flex;justify-content:space-between;align-items:center}.settings-actions span{font-size:8px;color:#888a91}.opencode-grid{height:calc(100% - 43px);display:grid;grid-template-columns:1fr 1fr;grid-template-rows:minmax(100px,.8fr) minmax(130px,1.2fr);gap:9px}.connection-card{display:flex;flex-direction:column;justify-content:space-between}.connection-state{display:flex;align-items:center;gap:7px;font-size:10px;font-weight:600}.connection-card button{height:28px;font-size:9px}.steps{display:grid;gap:6px}.use-step{display:grid;grid-template-columns:19px 1fr;gap:7px;align-items:start}.use-step b{font-size:9px}.use-step span{display:block;color:#888a91;font-size:8.5px}.maintenance-grid{height:calc(100% - 43px);display:grid;grid-template-columns:1fr 1fr;grid-template-rows:minmax(100px,1fr) minmax(100px,1fr) auto;gap:9px}.restore-row{display:flex;gap:5px}.restore-row select,.restore-row button{height:29px;font-size:9px}.loc{font-size:8.5px;color:#777980;line-height:1.6;overflow-wrap:anywhere}.sudo-modal{position:fixed;inset:0;z-index:30;display:grid;place-items:center;padding:18px;background:#18202d55;backdrop-filter:blur(5px)}.sudo-modal.hidden{display:none}.sudo-card{width:min(370px,100%);padding:20px;border:1px solid #e4e5e9;border-radius:15px;background:#fff;box-shadow:0 24px 70px #11182735}.sudo-card .brandmark{margin-bottom:13px}.sudo-card h2{font-size:17px;margin:0 0 5px;letter-spacing:-.02em}.sudo-card p{font-size:11px;line-height:1.55;color:#777980;margin:0 0 15px}.sudo-actions{display:flex;justify-content:flex-end;gap:7px;margin-top:12px}.sudo-error{min-height:15px;margin-top:8px;color:#c33;font-size:10px}.setup-success{min-height:58px;margin:-1px 0 8px;padding:9px 12px;display:flex;align-items:center;gap:10px;border:1px solid #a9dfc4;border-radius:10px;background:linear-gradient(100deg,#effaf4,#f7fcf9);box-shadow:0 2px 8px #1987540b}.setup-success.hidden{display:none}.setup-success-icon{width:30px;height:30px;border-radius:50%;display:grid;place-items:center;background:#2aab70;color:#fff;font-size:18px;font-weight:750;flex:none}.setup-success-copy{min-width:0;display:grid;gap:2px}.setup-success-copy strong{font-size:11px;color:#176641}.setup-success-copy span{font-size:9px;color:#527563}.setup-success-actions{display:flex;gap:5px;margin-left:auto}.setup-success-actions button{height:26px;font-size:9px}.logbox.complete{width:min(680px,calc(100vw - 238px));border-color:#8ed3ad;box-shadow:0 14px 42px #17834a24}.logbox.complete .loghead{background:#effaf4;border-bottom-color:#d7efdf}.logbox.complete .logtitle{font-size:11px;color:#176641}.logbox.complete .logdot{width:10px;height:10px;background:#29a879!important}.logbox.complete .job-progress{padding:12px 16px 10px;background:#fbfffc}.logbox.complete .job-progress-head{font-size:12px;color:#176641}.logbox.complete .job-progress-head span{font-size:10px}.logbox.complete .job-track{height:6px;margin:8px 0}.logbox.complete .job-detail{font-size:10px;color:#527563;white-space:normal}.logbox.complete .log{max-height:18vh;font-size:9px}.job-progress{padding:8px 12px 7px;border-bottom:1px solid #eeeef1;background:#fff}.job-progress-head{display:flex;justify-content:space-between;gap:10px;align-items:center;font-size:9px;color:#4d5057}.job-progress-head strong{font-weight:650;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.job-progress-head span{font-variant-numeric:tabular-nums;color:#85878e;flex:none}.job-track{height:4px;background:#edf0f5;border-radius:9px;overflow:hidden;margin:6px 0 5px}.job-bar{height:100%;width:34%;border-radius:9px;background:linear-gradient(90deg,#62a7ff,#087cff);transform:translateX(-120%)}.job-progress.running .job-bar{animation:job-sweep 1.35s ease-in-out infinite}.job-progress.done .job-bar{width:100%;transform:none;animation:none;background:#29a879}.job-progress.failed .job-bar{width:100%;transform:none;animation:none;background:#d84848}.job-detail{font-size:8.5px;color:#73767e;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.job-progress.waiting .job-detail{color:#94600b;font-weight:600}@keyframes job-sweep{0%{transform:translateX(-120%)}100%{transform:translateX(400%)}}.logdot.running{animation:job-pulse 1s ease-in-out infinite alternate}@keyframes job-pulse{to{opacity:.35;transform:scale(.78)}}.logbox{position:fixed;right:16px;bottom:13px;width:min(560px,calc(100vw - 238px));z-index:6;border:1px solid #dfe1e6;border-radius:12px;background:#fff;box-shadow:0 16px 50px #16243a22;overflow:hidden}.loghead{height:35px;padding:0 9px;display:flex;align-items:center;justify-content:space-between;background:#fbfbfd;border-bottom:1px solid #eeeef1}.loghead-left{display:flex;align-items:center;gap:7px;min-width:0}.logtitle{font-size:9px;font-weight:620;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.loghead button{height:22px;padding:0 7px;font-size:8px}.log{white-space:pre-wrap;overflow:auto;max-height:36vh;padding:10px 12px;margin:0;color:#45474e;background:#fff;font:9px/1.5 ui-monospace,SFMono-Regular,Consolas,monospace}.logbox.collapsed .log{display:none}.logbox.collapsed .loghead{border:0}.logbox.collapsed{width:auto;min-width:145px;max-width:calc(100vw - 24px)}.empty{color:#989aa0}.login{position:fixed;inset:0;background:#eceef3ef;display:grid;place-items:center;z-index:20;padding:20px}.login.hidden{display:none}.loginbox{width:min(350px,100%);padding:23px;border:1px solid #e0e1e6;border-radius:16px;background:#fff;box-shadow:0 20px 80px #27354b24}.loginbox h2{font-size:18px;margin:12px 0 4px}.loginbox p{color:var(--muted);font-size:10px}.loginbox button{width:100%;margin-top:4px}.login .notice{font-size:9px}.badge{display:inline-flex;border-radius:20px;background:#eaf8f2;color:#21885f;padding:3px 7px;font-size:8px}@media(max-width:850px){.shell{grid-template-columns:175px minmax(0,1fr)}.sidebar{padding-left:8px;padding-right:8px}.main{padding-left:15px;padding-right:15px}.setup-layout{grid-template-columns:minmax(0,1fr) 190px}.setup-item{grid-template-columns:26px minmax(0,1fr) 78px 90px;gap:5px}.logbox{width:min(500px,calc(100vw - 193px))}}@media(max-width:680px){html,body{height:auto;min-height:100%;overflow:auto}.shell{height:auto;min-height:100dvh;display:flex;flex-direction:column}.sidebar{height:auto;flex:none;padding:8px 9px;border-right:0;border-bottom:1px solid var(--line)}.brand{height:30px;padding:0 4px 6px}.brandmeta,.navlabel,.sidefoot{display:none}.nav{display:flex;overflow-x:auto}.nav button{width:auto;flex:none;padding:0 7px;font-size:9px}.navico{width:14px;margin-right:3px}.main{height:auto;min-height:calc(100dvh - 80px);display:flex;flex-direction:column;padding:0 10px 14px}.topbar{min-height:54px}.topbar h1{font-size:15px}.source-chip{max-width:105px}.content{overflow:visible;padding-top:9px}.section{height:auto}.section.active{display:block}.sectionhead{height:auto;min-height:40px}.overview-layout,.workspace-grid,.setup-layout,.opencode-grid,.maintenance-grid{height:auto;grid-template-columns:1fr;grid-template-rows:auto;gap:8px}.overview-layout{padding-bottom:40px}.surface{padding:11px}.quickbar{grid-column:auto}.setup-list{grid-template-rows:none}.setup-item{min-height:53px;grid-template-columns:25px minmax(0,1fr) 74px 84px}.setup-side{gap:6px}.rag-pane{height:auto;min-height:240px}.rag-pane.active{display:block}.rag-overview{grid-template-columns:1fr;height:auto}.search-card{min-height:300px}.settings-layout{height:420px}.opencode-grid,.maintenance-grid{padding-bottom:40px}.logbox{right:8px;bottom:7px;width:calc(100vw - 16px)}.log{max-height:34dvh}}\n/* Keep short cards content-sized instead of stretching them to the viewport. */
.workspace-grid,.maintenance-grid,.opencode-grid{height:auto;max-height:calc(100% - 43px);grid-template-rows:auto;grid-auto-rows:min-content;align-content:start}
.overview-layout{height:auto;grid-template-rows:auto auto;align-content:start}
.overview-layout>.surface{min-height:0}
.setup-layout{height:auto;max-height:calc(100% - 78px);align-content:start}
.setup-list{height:auto;grid-template-rows:repeat(4,minmax(58px,auto));align-content:start;padding:2px 12px}
.setup-item{min-height:58px}
.setup-side{height:auto;min-height:150px;align-self:start}
.setup-success:not(.hidden)~.setup-summary~.setup-layout{max-height:calc(100% - 140px)}
.rag-pane{height:auto;max-height:calc(100% - 83px)}
.rag-overview{height:auto;align-content:start}
.rag-action-card{min-height:148px;justify-content:center;padding:16px}
.search-card{height:auto;min-height:150px}
.settings-layout{height:min(420px,100%)}
@media(max-height:720px){.setup-item{min-height:52px}.setup-list{grid-template-rows:repeat(4,minmax(52px,auto))}.rag-action-card{min-height:128px}}
@media(max-width:760px){.workspace-grid,.maintenance-grid,.opencode-grid{max-height:none}.rag-pane{max-height:none}.setup-layout{max-height:none}.overview-layout{max-height:none}}
/* Smartphone presentation: safe-area-aware canvas, scrollable pages, and bottom app navigation. */
@media(max-width:680px){
 html,body{width:100%;height:100%;min-height:100%;overflow-x:hidden;overflow-y:auto;-webkit-text-size-adjust:100%;overscroll-behavior-y:contain}
 body{font-size:15px;padding-bottom:env(safe-area-inset-bottom)}
 .shell{width:100%;min-height:100dvh;height:auto;display:block;padding-bottom:calc(68px + env(safe-area-inset-bottom))}
 .sidebar{position:fixed;left:0;right:0;top:auto;bottom:0;z-index:12;width:100%;height:calc(62px + env(safe-area-inset-bottom));min-height:62px;padding:4px 4px calc(4px + env(safe-area-inset-bottom));display:block;background:#fbfbfded;border:0;border-top:1px solid #dedfe5;box-shadow:0 -4px 20px #1a24320d;backdrop-filter:blur(18px)}
 .brand,.brandmeta,.navlabel,.sidefoot{display:none}
 .nav{height:100%;display:grid;grid-template-columns:repeat(6,minmax(0,1fr));gap:1px;overflow:visible}
 .nav button{height:100%;width:100%;min-width:0;padding:4px 1px 2px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;border:0;border-radius:9px;background:transparent;color:#64666d;font-size:9px;line-height:1.1;white-space:normal}
 .nav button.active{background:#eaf3ff;color:#087cff;box-shadow:none}
 .navico{width:auto;height:18px;margin:0;font-size:15px;line-height:18px}
 .main{width:100%;height:auto;min-height:100dvh;display:flex;flex-direction:column;padding:0 12px calc(16px + env(safe-area-inset-bottom))}
 .topbar{position:sticky;top:0;z-index:5;min-height:60px;padding:5px 0;background:#f5f5f7ed;backdrop-filter:blur(14px);gap:6px}
 .kicker{font-size:8px}.topbar h1{font-size:18px;margin-top:2px}.topright{gap:4px}.source-chip{max-width:min(38vw,155px);height:27px;font-size:9px}.state-chip{display:none}.activity-toggle{height:30px;font-size:10px;padding:0 8px}
 .notice{margin:8px 0 2px;font-size:11px;line-height:1.4}
 .content{overflow:visible;min-height:0;padding-top:10px}
 .section{height:auto;min-height:0}.section.active{display:block}.sectionhead{height:auto;min-height:0;margin:0 0 11px;align-items:center}.sectionhead h2{font-size:17px}.sectionhead p{font-size:11px;line-height:1.4}.sectionhead>button{height:34px;font-size:11px}
 .surface{padding:14px;border-radius:13px;box-shadow:0 2px 10px #202a3a08}
 .overview-layout,.workspace-grid,.setup-layout,.opencode-grid,.maintenance-grid{width:100%;height:auto;max-height:none;grid-template-columns:minmax(0,1fr);grid-template-rows:auto;grid-auto-rows:auto;align-content:start;gap:9px;padding-bottom:8px}
 .overview-layout>.surface,.workspace-grid>.surface,.opencode-grid>.surface,.maintenance-grid>.surface{min-height:0}
 .stats{grid-template-columns:repeat(2,minmax(0,1fr))}.stat{padding:10px}.statlabel{font-size:10px}.statvalue{font-size:19px}
 .quickbar{grid-column:auto;gap:7px}.quickbar button,.quickbar .primary{height:36px;font-size:11px}
 .source-form{gap:7px}.field,select{height:42px;padding:0 11px;font-size:14px}.source-form button{height:42px;font-size:12px}.pathhint{font-size:10px;white-space:normal;overflow-wrap:anywhere}
 .setup-summary{height:auto;min-height:34px;flex-wrap:wrap;gap:5px;margin:4px 0 9px}.setup-summary span{font-size:10px}.mini-pill{font-size:9px}
 .setup-success{align-items:flex-start;flex-wrap:wrap;padding:12px}.setup-success-icon{width:28px;height:28px}.setup-success-copy{flex:1 1 calc(100% - 42px)}.setup-success-copy strong{font-size:12px}.setup-success-copy span{font-size:10px;line-height:1.35}.setup-success-actions{margin:3px 0 0 38px}.setup-success-actions button{height:34px;font-size:11px}
 .setup-layout{max-height:none}.setup-list{height:auto;grid-template-rows:none;padding:2px 12px}.setup-item{min-height:68px;grid-template-columns:30px minmax(0,1fr) 75px;grid-template-rows:auto auto;gap:2px 8px;padding:9px 0}.setup-icon{grid-row:1/3;width:28px;height:28px}.setup-item>div:nth-child(2){grid-column:2;grid-row:1/3}.setup-title{font-size:12px}.setup-copy{font-size:10px;line-height:1.3}.setup-item .status{grid-column:3;grid-row:1;font-size:10px}.setup-item button{grid-column:3;grid-row:2;height:29px;padding:0 7px;font-size:10px}.setup-side{min-height:0;gap:10px}.setup-side select{margin-bottom:5px}.setup-note{font-size:10px;line-height:1.45}
 .rag-tabs{position:sticky;top:60px;z-index:4;padding:4px 0 8px;background:#f5f5f7ed;backdrop-filter:blur(12px)}.rag-tabs button{height:34px;padding:0 13px;font-size:11px}.rag-pane{max-height:none;min-height:0;height:auto}.rag-overview{height:auto;grid-template-columns:minmax(0,1fr);gap:9px}.rag-action-card{min-height:0;padding:17px}.rag-action-card h3{font-size:13px}.rag-action-card p{font-size:11px;line-height:1.4}.compact-actions button{height:36px;padding:0 12px;font-size:11px}.search-card{height:auto;min-height:0;display:block}.search-card .surface-title{font-size:13px}.search-form{display:flex;gap:7px;margin:12px 0}.search-form button{height:42px}.search-tip{font-size:10px}.settings-layout{height:55dvh;min-height:300px}.settings-layout textarea{font-size:12px}.settings-actions{gap:8px;flex-wrap:wrap}.settings-actions span{font-size:10px}
 .opencode-grid,.maintenance-grid{padding-bottom:8px}.connection-card{gap:12px}.connection-card button,.maintenance-grid button{height:36px;font-size:11px}.restore-row{gap:6px}.restore-row select,.restore-row button{height:38px;font-size:11px}.loc{font-size:10px;line-height:1.5}
 .logbox{position:fixed;left:8px;right:8px;bottom:calc(68px + env(safe-area-inset-bottom));width:auto;max-height:58dvh;z-index:11;border-radius:14px}.loghead{height:42px;padding:0 11px}.logtitle{font-size:11px}.loghead button{height:30px;padding:0 9px;font-size:10px}.log{max-height:37dvh;padding:10px;font-size:10px;overflow:auto}.logbox.complete{width:auto;max-height:62dvh}.logbox.complete .log{max-height:28dvh}
 .sudo-modal{padding:14px}.sudo-card{width:min(420px,100%);padding:20px;border-radius:17px}.sudo-card h2{font-size:20px}.sudo-card p{font-size:13px}.sudo-card .field{height:46px;font-size:16px}.sudo-actions button{height:42px;font-size:12px}
 .login{padding:calc(18px + env(safe-area-inset-top)) 16px calc(18px + env(safe-area-inset-bottom))}.loginbox{width:min(420px,100%);padding:23px}.loginbox h2{font-size:21px}.loginbox p{font-size:13px}.loginbox .field{height:46px;font-size:16px}.loginbox button{height:42px;font-size:13px}
}
@media(max-width:380px){.nav button{font-size:8px}.navico{font-size:14px}.main{padding-left:9px;padding-right:9px}.source-chip{max-width:34vw}.setup-item{grid-template-columns:27px minmax(0,1fr) 67px;gap:2px 6px}.setup-title{font-size:11px}}
@media(orientation:landscape) and (max-height:500px) and (max-width:950px){.sidebar{height:54px;min-height:54px}.nav{grid-template-columns:repeat(6,minmax(0,1fr))}.nav button{flex-direction:row;font-size:10px}.navico{height:auto}.shell{padding-bottom:58px}.logbox{bottom:60px}}
</style></head><body>
<div class="login" id="login"><div class="loginbox"><div class="brandmark">R</div><div class="kicker" style="margin-top:14px">Local RAG Studio</div><h2>Welcome back</h2><p>Enter the password from <code>password.txt</code> beside the manager script.</p><input id="passwordInput" class="field" type="password" placeholder="Password" autocomplete="current-password"><button class="primary" id="loginButton">Continue</button><div class="notice">Use a unique password on trusted networks. The connection uses HTTP.</div><p id="loginError"></p></div></div>
<div class="shell" id="app" style="display:none"><aside class="sidebar"><div class="brand"><div class="brandmark">R</div><div><div class="brandname">RAG Studio</div><span class="brandmeta">Local knowledge workspace</span></div></div><div class="navlabel">Workspace</div><nav class="nav" id="nav"><button class="active" data-page="overview"><i class="navico">◉</i>Overview</button><button data-page="workspace"><i class="navico">▤</i>Sources</button><button data-page="setup"><i class="navico">⌘</i>Setup</button><button data-page="rag"><i class="navico">⌕</i>Ingest & search</button><button data-page="opencode"><i class="navico">⌘</i>OpenCode</button><button data-page="maintenance"><i class="navico">↻</i>Maintenance</button></nav><div class="sidefoot"><span>Running on WSL / Kali</span><button id="logout">Lock dashboard</button></div></aside>
<main class="main"><header class="topbar"><div><div class="kicker">RAG workspace</div><h1 id="pageTitle">Overview</h1></div><div class="topright"><div class="source-chip"><span class="state-dot"></span><b id="sourceSummary">Loading project…</b></div><div class="state-chip" id="connLabel">Ready</div><button id="activityToggle" class="activity-toggle">Activity</button></div></header><div class="notice hidden" id="securityNotice"></div><div class="content">
<section class="section active" id="page-overview"><div class="sectionhead"><div><h2>Project overview</h2><p>Your local index, source folder, and setup at a glance.</p></div><button id="refresh">Refresh</button></div><div class="overview-layout"><div class="surface"><div class="surface-title">Index status</div><div class="source-line" id="sourceSummaryMirror">No source selected</div><div class="stats"><div class="stat"><div class="statlabel">Files</div><div class="statvalue" id="fileCount">—</div></div><div class="stat"><div class="statlabel">Chunks</div><div class="statvalue" id="chunkCount">—</div></div><div class="stat"><div class="statlabel">Search index</div><div class="statvalue" id="indexState">—</div></div><div class="stat"><div class="statlabel">Python venv</div><div class="statvalue" id="venvState">—</div></div></div><div class="pathline" id="projectPath">Project path loading…</div></div><div class="surface"><div class="surface-title">Getting started</div><div class="surface-copy">The short path from folder to OpenCode.</div><div class="flow"><div class="flowrow"><div class="num">1</div><div><div class="flowtitle">Choose a source</div><div class="flowdesc">Select your notes or documents.</div></div><button data-goto="workspace">Choose</button></div><div class="flowrow"><div class="num">2</div><div><div class="flowtitle">Prepare setup</div><div class="flowdesc">Python, PyTorch, and RAG modules.</div></div><button data-goto="setup">Setup</button></div><div class="flowrow"><div class="num">3</div><div><div class="flowtitle">Build the index</div><div class="flowdesc">Ingestion creates the searchable index.</div></div><button data-goto="rag">Ingest</button></div><div class="flowrow"><div class="num">4</div><div><div class="flowtitle">Connect OpenCode</div><div class="flowdesc">Search local notes in your sessions.</div></div><button data-goto="opencode">Connect</button></div></div></div><div class="surface quickbar"><strong>Quick actions</strong><button data-action="scan">Scan</button><button class="primary" data-action="ingest">Build / update</button><button data-goto="rag" data-rag-view="search">Search</button><button data-action="stats">Statistics</button><span class="footer-hint">Source files stay read-only.</span></div></div></section>
<section class="section" id="page-workspace"><div class="sectionhead"><div><h2>Sources & files</h2><p>Select the folder to index and inspect its contents.</p></div></div><div class="workspace-grid"><div class="surface"><div class="surface-title">Source folder</div><div class="surface-copy">Use a path visible inside WSL. Windows folders are usually under <code>/mnt/c/</code>.</div><div class="source-form"><input id="sourcePath" class="field" placeholder="/mnt/c/Users/you/Documents/notes"><button id="setSource" class="primary">Use folder</button></div><div id="sourcePathHint" class="pathhint">No source selected</div></div><div class="surface"><div class="surface-title">Quick inventory</div><div class="surface-copy">File counts, size, and largest Markdown files.</div><button data-action="quick-inventory">Run inventory</button></div><div class="surface"><div class="surface-title">Detailed inventory</div><div class="surface-copy">File types, largest files, Markdown details, and subfolders.</div><button data-action="deep-inventory">Detailed inventory</button></div><div class="surface"><div class="surface-title">Asset audit</div><div class="surface-copy">Missing embeds, unused images, and invalid JSON.</div><button data-action="audit">Run read-only audit</button></div></div></section>
<section class="section" id="page-setup"><div class="sectionhead"><div><h2>Setup</h2><p>Install the runtime in order. Existing environments are kept when possible.</p></div><button class="primary" id="fullSetup">Run recommended setup</button></div><div class="setup-success hidden" id="setupComplete"><div class="setup-success-icon">✓</div><div class="setup-success-copy"><strong>Setup complete — your RAG environment is ready</strong><span>All five setup steps are finished. You can now build your first index or connect it to OpenCode.</span></div><div class="setup-success-actions"><button data-goto="rag">Build index</button><button data-goto="opencode">OpenCode</button></div></div><div class="setup-summary"><span>System</span><span class="mini-pill" id="sysBadge">Checking…</span><span>Venv</span><span class="mini-pill" id="venvBadge">Checking…</span><span>PyTorch</span><span class="mini-pill" id="torchBadge">Checking…</span><span>RAG</span><span class="mini-pill" id="ragBadge">Checking…</span></div><div class="setup-layout"><div class="surface setup-list"><div class="setup-item"><div class="setup-icon">⌘</div><div><div class="setup-title">System prerequisites</div><div class="setup-copy">Python, Git, compiler, and utilities.</div></div><div class="status" id="systemStatus">Check system</div><button data-action="setup-system">Install</button></div><div class="setup-item"><div class="setup-icon">◫</div><div><div class="setup-title">Python virtual environment</div><div class="setup-copy">Shared runtime for embeddings and indexing.</div></div><div class="status" id="venvStatus">Check venv</div><button data-action="setup-venv">Create</button></div><div class="setup-item"><div class="setup-icon">◉</div><div><div class="setup-title">PyTorch</div><div class="setup-copy">Choose CPU or CUDA for NVIDIA.</div></div><div class="status" id="torchStatus">Check PyTorch</div><button data-action="setup-torch" data-payload="torch">Install</button></div><div class="setup-item"><div class="setup-icon">⌕</div><div><div class="setup-title">RAG modules</div><div class="setup-copy">Embeddings, parsers, ChromaDB, MCP.</div></div><div class="status" id="ragStatus">Check modules</div><button data-action="setup-rag">Install</button></div><div class="setup-item"><div class="setup-icon">⌘</div><div><div class="setup-title">OpenCode CLI</div><div class="setup-copy">Installed with the official Linux installer.</div></div><div class="status" id="opencodeStatus">Check OpenCode</div><button data-action="setup-opencode">Install / check</button></div></div><div class="surface setup-side"><div><div class="surface-title">PyTorch build</div><div class="surface-copy">CUDA is recommended when available.</div><select id="torchBuild"><option value="cu128">NVIDIA · CUDA 12.8</option><option value="cu126">NVIDIA · CUDA 12.6</option><option value="cpu">CPU only</option><option value="pypi">Default PyPI</option></select><button data-action="gpu">Check GPU</button><button data-action="dependencies" style="margin-top:5px">Check dependencies</button></div><div class="setup-note">System package installation may ask for your Linux password in the WSL terminal running this app. Keep that terminal open while setup runs. PyTorch downloads may be large. OpenCode is installed from its official installer if needed.</div></div></div></section>
<section class="section" id="page-rag"><div class="sectionhead"><div><h2>Ingest & search</h2><p>Scan and preview inspect files. Ingestion creates or updates the index.</p></div><button id="ragStats" data-action="stats">Statistics</button></div><div class="rag-tabs"><button class="active" data-ragtab="ingest">Ingestion</button><button data-ragtab="search">Search</button><button data-ragtab="settings">Settings</button></div><div class="rag-pane active" id="rag-ingest"><div class="rag-overview"><div class="surface rag-action-card"><h3>Before ingesting</h3><p>Check what will be indexed before building.</p><div class="compact-actions"><button data-action="scan">Scan files</button><button data-action="preview">Preview chunks</button></div></div><div class="surface rag-action-card"><h3>Build the index</h3><p>Incremental runs add changes and remove deleted files.</p><div class="compact-actions"><button class="primary" data-action="ingest">Build / update</button><button class="danger" data-action="rebuild" data-confirm="REBUILD">Rebuild</button></div></div></div></div><div class="rag-pane" id="rag-search"><div class="surface search-card"><div><div class="surface-title">Search your local knowledge</div><div class="surface-copy">Combines semantic and keyword matching to find relevant excerpts.</div></div><form class="search-form" id="searchForm"><input id="query" class="field" placeholder="Ask a question or enter a topic…"><button class="primary">Search</button></form><div class="search-tip">Results appear in Activity. The first search may load the embedding model.</div></div></div><div class="rag-pane" id="rag-settings"><div class="surface settings-layout"><textarea id="settingsText" spellcheck="false" placeholder="Load ingestion settings…"></textarea><div class="settings-actions"><span>JSON · chunking · file types · model · device</span><div class="compact-actions"><button id="loadSettings">Reload</button><button class="primary" id="saveSettings">Save</button></div></div></div></div></section>
<section class="section" id="page-opencode"><div class="sectionhead"><div><h2>OpenCode</h2><p>Register this index as a local MCP search tool.</p></div></div><div class="opencode-grid"><div class="surface connection-card"><div><div class="connection-state"><span class="state-dot"></span>Local search server</div><p class="surface-copy" style="margin-top:7px">OpenCode starts the process when needed. Build the index before connecting.</p></div><button class="primary" data-action="connect">Register / refresh</button></div><div class="surface connection-card"><div><div class="surface-title">Disconnect</div><p class="surface-copy">Removes only the global localrag entry. Restart OpenCode to apply it.</p></div><button class="danger" data-action="disconnect" data-confirm="DISCONNECT">Disconnect</button></div><div class="surface" style="grid-column:1/-1"><div class="surface-title">Use your notes in OpenCode</div><div class="steps" style="margin-top:9px"><div class="use-step"><div class="num">1</div><div><b>Run /mcps</b><span>Confirm localrag is connected.</span></div></div><div class="use-step"><div class="num">2</div><div><b>Choose DeepSeek</b><span>Use /connect and /models to select your provider and model.</span></div></div><div class="use-step"><div class="num">3</div><div><b>Ask with local context</b><span>“Search my local notes for … and answer using those sources.”</span></div></div></div></div></div></section>
<section class="section" id="page-maintenance"><div class="sectionhead"><div><h2>Maintenance</h2><p>Manage backups and generated index data.</p></div></div><div class="maintenance-grid"><div class="surface"><div class="surface-title">Create backup</div><div class="surface-copy">Saves the index and settings as a compressed archive.</div><button data-action="backup">Back up index</button></div><div class="surface"><div class="surface-title">Restore backup</div><div class="surface-copy">Replaces the current index and settings.</div><div class="restore-row"><select id="backupSelect"><option value="">No backups found</option></select><button class="danger" data-action="restore" data-confirm="RESTORE">Restore</button></div></div><div class="surface"><div class="surface-title">Delete local index</div><div class="surface-copy">Search data is deleted; source files and Python remain.</div><button class="danger" data-action="delete-index" data-confirm="DELETE INDEX">Delete index</button></div><div class="surface"><div class="surface-title">Project location</div><div class="loc" id="locations">Loading…</div></div><div class="surface" style="grid-column:1/-1"><div class="surface-title">Full undo</div><div class="surface-copy">Disconnect OpenCode and remove the built index. Settings, backups, and Python stay.</div><button class="danger" id="undoAll">Disconnect and delete index</button></div></div></section>
</div></main></div>
<div class="sudo-modal hidden" id="sudoModal"><form class="sudo-card" id="sudoForm"><div class="brandmark">R</div><h2>Linux password required</h2><p>Enter your WSL password to install system prerequisites. Use the local http://localhost page; it is not saved.</p><input class="field" id="sudoPassword" type="password" autocomplete="current-password" placeholder="Linux password" required><div class="sudo-actions"><button type="button" id="sudoCancel">Not now</button><button class="primary" type="submit">Continue</button></div><div class="sudo-error" id="sudoError"></div></form></div>
<div class="logbox collapsed" id="logbox"><div class="loghead"><div class="loghead-left"><span class="logdot" id="logdot"></span><span class="logtitle" id="logTitle">Activity · Ready</span></div><div class="compact-actions"><button id="clearLog">Clear</button><button id="activityClose">Hide</button></div></div><div class="job-progress hidden" id="jobProgress" aria-live="polite"><div class="job-progress-head"><strong id="jobStep">Preparing task</strong><span id="jobClock">0:00</span></div><div class="job-track"><div class="job-bar" id="jobBar"></div></div><div class="job-detail" id="jobDetail">Waiting for command output…</div></div><pre class="log empty" id="log">Choose an action to see its output here.</pre></div>
<script>
const $=s=>document.querySelector(s), $$=s=>[...document.querySelectorAll(s)];const LOCAL_SETUP=['localhost','127.0.0.1','::1'].includes(location.hostname);let password=sessionStorage.getItem('ragPassword')||'',state=null,busy=false,settingsLoaded=false;
const titles={overview:['Overview','Your source, index, and setup at a glance.'],workspace:['Sources & files','Choose what the indexer should read.'],setup:['Setup','Run setup to see each stage, live package output, and elapsed time in Activity.'],rag:['Ingest & search','Build the local index and find relevant notes.'],opencode:['OpenCode','Connect your local search tool.'],maintenance:['Maintenance','Back up, restore, or remove generated data.']};
function setLog(title,text,empty=false){$('#logTitle').textContent=title;const log=$('#log');log.textContent=text||'';log.classList.toggle('empty',empty||!text);if(busy)log.scrollTop=log.scrollHeight}function openActivity(){$('#logbox').classList.remove('collapsed')}
function elapsedLabel(started){const seconds=Math.max(0,Math.floor((Date.now()-started)/1000));return `${Math.floor(seconds/60)}:${String(seconds%60).padStart(2,'0')}`}
function progressDetail(action,output){const clean=(output||'').replace(/\x1b\[[0-?]*[ -/]*[@-~]/g,'').replace(/\r/g,'\n');if(/RAG-SUDO.*password|password.*RAG-SUDO/i.test(clean)||/password for [^:]+:/i.test(clean)||/password.*:/i.test(clean))return 'Waiting for sudo password · switch to the WSL terminal, type it, then press Enter (input stays hidden).';if(/no password was provided|a terminal is required|no tty present/i.test(clean))return 'Sudo needs an interactive WSL terminal. Restart the manager from a WSL terminal, then retry.';const lines=clean.split('\n').map(x=>x.trim()).filter(Boolean);const last=(lines.at(-1)||'').slice(-180);let phase=({ 'setup-system':'Updating package lists and installing system prerequisites…','setup-venv':'Creating the Python virtual environment…','setup-torch':'Installing PyTorch and the selected build…','setup-rag':'Installing RAG packages…' })[action]||'Running command…';if(/Downloading|download|Collecting/i.test(last))phase='Downloading packages · '+last;if(/Installing collected packages|Installing package/i.test(last))phase='Installing packages · '+last;if(/Successfully installed/i.test(last))phase=last;if(/Get:\d|Hit:\d|Ign:\d|Reading package lists|Unpacking |Setting up /i.test(last))phase=last;return last?`${phase}  ·  ${last}`:phase}
function renderJobProgress(title,action,output,meta,state='running'){const box=$('#jobProgress');box.classList.remove('hidden','running','done','failed','waiting');box.classList.add(state);$('#jobStep').textContent=meta.total>1?`Step ${meta.step} of ${meta.total} · ${title}`:title;$('#jobClock').textContent=elapsedLabel(meta.startedAt);if(meta.lastOutput!==output){meta.lastOutput=output;meta.lastOutputAt=Date.now()}let detail=progressDetail(action,output);const quiet=Math.floor((Date.now()-(meta.lastOutputAt||meta.startedAt))/1000);if(state==='running'&&quiet>=12&&!detail.startsWith('Waiting for sudo password')&&!detail.startsWith('Sudo needs an interactive'))detail=`No new output for ${quiet}s · still running. Check the WSL terminal for a sudo prompt or check network activity.`;$('#jobDetail').textContent=detail;if(detail.startsWith('Waiting for sudo password')||detail.startsWith('No new output'))box.classList.add('waiting');$('#logdot').classList.toggle('running',state==='running');$('#logdot').style.background=state==='running'?'#f0a62d':state==='done'?'#29a879':'#d84848'}
async function api(url,opts={}){opts.headers={...(opts.headers||{}),'X-RAG-Password':password};if(opts.body)opts.headers['Content-Type']='application/json';const r=await fetch(url,opts);const d=await r.json();if(!r.ok)throw Error(d.error||'Request failed');return d}
async function unlock(){password=$('#passwordInput').value;try{await api('/api/state');sessionStorage.setItem('ragPassword',password);$('#login').classList.add('hidden');$('#app').style.display='grid';$('#loginError').textContent='';await refreshState()}catch(e){password='';$('#loginError').textContent='Password not accepted or the manager is unavailable.'}}
$('#loginButton').onclick=unlock;$('#passwordInput').onkeydown=e=>{if(e.key==='Enter')unlock()};$('#logout').onclick=()=>{sessionStorage.removeItem('ragPassword');password='';$('#app').style.display='none';$('#login').classList.remove('hidden')};$('#activityToggle').onclick=openActivity;$('#activityClose').onclick=()=>$('#logbox').classList.add('collapsed');$('#clearLog').onclick=()=>{if(busy)return;setLog('Activity · Ready','Choose an action to see its output here.',true);$('#jobProgress').classList.add('hidden')};$('#refresh').onclick=refreshState;
function go(page){$$('.section').forEach(x=>x.classList.remove('active'));$('#page-'+page).classList.add('active');$$('#nav button').forEach(b=>b.classList.toggle('active',b.dataset.page===page));$('#pageTitle').textContent=titles[page][0];if(page==='rag'&&!settingsLoaded)loadSettings()}
$('#nav').onclick=e=>{const b=e.target.closest('[data-page]');if(b)go(b.dataset.page)};$$('[data-goto]').forEach(b=>b.onclick=()=>{go(b.dataset.goto);if(b.dataset.ragView)selectRagTab(b.dataset.ragView)});
function selectRagTab(tab){$$('[data-ragtab]').forEach(b=>b.classList.toggle('active',b.dataset.ragtab===tab));$$('.rag-pane').forEach(p=>p.classList.toggle('active',p.id==='rag-'+tab));if(tab==='settings'&&!settingsLoaded)loadSettings()}
$$('[data-ragtab]').forEach(b=>b.onclick=()=>selectRagTab(b.dataset.ragtab));
async function refreshState(){try{state=await api('/api/state');const src=state.source||'No source selected';$('#sourceSummary').textContent=src;$('#sourceSummaryMirror').textContent=src;$('#fileCount').textContent=(state.files??0).toLocaleString();$('#chunkCount').textContent=(state.chunks??0).toLocaleString();$('#indexState').textContent=state.index_ready?'Ready':'Not built';$('#venvState').textContent=state.venv_ready?'Ready':'Missing';$('#projectPath').textContent=state.project||'—';$('#sourcePath').value=state.source||'';$('#sourcePathHint').textContent=state.source?'Current source: '+state.source:'Select a WSL-visible folder path.';$('#locations').textContent='Workspace: '+state.workspace+'\\nProject: '+state.project;$('#sysBadge').textContent=state.system_ready?'Ready':'Needs setup';$('#venvBadge').textContent=state.venv_ready?'Ready':'Missing';$('#torchBadge').textContent=state.torch_ready?'Ready':'Missing';$('#ragBadge').textContent=state.rag_ready?'Ready':'Missing';$('#setupComplete').classList.toggle('hidden',!(state.system_ready&&state.venv_ready&&state.torch_ready&&state.rag_ready&&state.opencode_ready));for(const [id,ready,yes,no] of [['systemStatus',state.system_ready,'Ready','Not installed'],['venvStatus',state.venv_ready,'Ready','Not created'],['torchStatus',state.torch_ready,'Ready','Not installed'],['ragStatus',state.rag_ready,'Ready','Not installed'],['opencodeStatus',state.opencode_ready,'Ready','Not installed']]){$('#'+id).textContent=ready?yes:no;$('#'+id).classList.toggle('ready',ready)}const sel=$('#backupSelect');sel.innerHTML='';if(!state.backups.length)sel.add(new Option('No backups found',''));else state.backups.forEach(x=>sel.add(new Option(x.name,x.path)))}catch(e){setLog('Status error',e.message);openActivity()}}
async function runAction(action,payload={},title=null,progress=null){if(busy)return false;busy=true;openActivity();$$('[data-action]').forEach(b=>b.disabled=true);const label=title||action.replaceAll('-',' '),meta={step:progress?.step||1,total:progress?.total||1,startedAt:progress?.startedAt||Date.now()};renderJobProgress(label,action,'',meta);setLog(label+' · Starting','Starting command…');let success=false;try{const j=await api('/api/action',{method:'POST',body:JSON.stringify({action,payload})});window.activeSudoJob=j.id;let done=false,status;while(!done){await new Promise(r=>setTimeout(r,650));status=await api('/api/job/'+j.id);const output=status.output||'';const sudoPrompts=(output.match(/\[RAG-SUDO\]/g)||[]).length;if(action==='setup-system'&&sudoPrompts>(meta.passwordPrompts||0)){meta.passwordPrompts=sudoPrompts;$('#sudoError').textContent=sudoPrompts>1?'That password was not accepted. Try again.':'';$('#sudoPassword').value='';$('#sudoModal').classList.remove('hidden');$('#sudoPassword').focus();meta.sudoJob=j.id}setLog(label+(status.status==='queued'?' · Queued':' · Running'),output||'Starting command…');renderJobProgress(label,action,output,meta,'running');done=status.status==='done';if(status.status==='error')throw Error(status.error||'Action failed')}success=status.exit_code===0;const finalState=success?'done':'failed';renderJobProgress(label,action,status.output||'',meta,finalState);$('#logTitle').textContent=label+(success?' · Complete':' · Finished with errors');if(success&&action.startsWith('setup-'))$('#logbox').classList.add('complete');else if(!success)$('#logbox').classList.remove('complete');if(action==='settings-save')settingsLoaded=true;if(action==='source-set')settingsLoaded=false;await refreshState()}catch(e){$('#log').textContent+='\n\n'+e.message;$('#logTitle').textContent='Action failed';renderJobProgress(label,action,$('#log').textContent,meta,'failed')}finally{busy=false;$('#logdot').classList.remove('running');$$('[data-action]').forEach(b=>b.disabled=false)}return success}
$$('[data-action]').forEach(b=>b.onclick=()=>{const a=b.dataset.action,p={};if(a==='setup-system'&&!LOCAL_SETUP){setLog('Local setup required','Open http://localhost:'+location.port+' on this computer to install system packages.',false);openActivity();return}if(a==='setup-torch')p.build=$('#torchBuild').value;if(a==='restore')p.archive=$('#backupSelect').value;if(b.dataset.confirm){const phrase=b.dataset.confirm;const message=phrase==='DELETE INDEX'?'Delete this project’s built index? This cannot be undone.':phrase==='REBUILD'?'Replace the current index by rebuilding from source?':'Remove localrag from OpenCode’s global configuration?';if(!confirm(message))return;p.confirm=phrase}runAction(a,p)});
$('#setSource').onclick=()=>{const path=$('#sourcePath').value.trim();if(path)runAction('source-set',{path},'Select source folder')};$('#searchForm').onsubmit=e=>{e.preventDefault();const query=$('#query').value.trim();if(query)runAction('search',{query},'Search results')};
async function loadSettings(){try{const d=await api('/api/settings');$('#settingsText').value=JSON.stringify(d.settings,null,2);settingsLoaded=true}catch(e){$('#settingsText').value='';setLog('Settings error',e.message);openActivity()}}$('#loadSettings').onclick=loadSettings;$('#saveSettings').onclick=()=>{try{runAction('settings-save',{settings:JSON.parse($('#settingsText').value)},'Save settings')}catch(e){setLog('Invalid settings','Please enter valid JSON. '+e.message);openActivity()}};
$('#undoAll').onclick=async()=>{if(!confirm('Disconnect OpenCode and delete the current project index? Your source files and Python environment will remain.'))return;if(await runAction('disconnect',{confirm:'DISCONNECT'},'Disconnect OpenCode'))await runAction('delete-index',{confirm:'DELETE INDEX'},'Delete index')};
$('#sudoForm').onsubmit=async e=>{e.preventDefault();const value=$('#sudoPassword').value;const button=$('#sudoForm button[type=submit]');button.disabled=true;try{await api('/api/job/'+window.activeSudoJob+'/sudo-password',{method:'POST',body:JSON.stringify({password:value})});$('#sudoPassword').value='';$('#sudoModal').classList.add('hidden')}catch(err){$('#sudoError').textContent=err.message}finally{button.disabled=false}};$('#sudoCancel').onclick=()=>{$('#sudoPassword').value='';$('#sudoModal').classList.add('hidden');$('#sudoError').textContent='';};
$('#fullSetup').onclick=async()=>{if(!LOCAL_SETUP){setLog('Local setup required','Open http://localhost:'+location.port+' on this computer to run recommended setup. LAN browsers can use the frontend, but cannot run system package installation.',false);openActivity();return}if(!confirm('Run prerequisites, create the venv, install the selected PyTorch build and RAG modules, and install OpenCode if needed? Enter your Linux password in the secure local dialog when asked.'))return;const steps=[['setup-system',{},'System prerequisites'],['setup-venv',{},'Python virtual environment'],['setup-torch',{build:$('#torchBuild').value},'PyTorch'],['setup-rag',{},'RAG packages'],['setup-opencode',{},'OpenCode CLI']],startedAt=Date.now();let allComplete=true;for(let i=0;i<steps.length;i++){const [a,p,t]=steps[i];if(!await runAction(a,p,t,{step:i+1,total:steps.length,startedAt})){allComplete=false;break}}if(allComplete){$('#setupComplete').classList.remove('hidden');$('#logbox').classList.add('complete');openActivity();$('#logTitle').textContent='✓ Setup complete — all 5 steps finished';$('#jobStep').textContent='All setup steps are complete';$('#jobDetail').textContent='System prerequisites, Python environment, PyTorch, RAG packages, and OpenCode are ready. Next: build your index or connect OpenCode.';$('#log').textContent='Setup completed successfully.\n\nSystem prerequisites  ✓\nPython virtual environment  ✓\nPyTorch  ✓\nRAG packages  ✓\nOpenCode CLI  ✓\n\nYou can close the manager; it is not required for indexing or OpenCode after setup.';$('#log').classList.remove('empty')}};
async function startApp(){try{const auth=await fetch('/api/auth').then(r=>r.json());if(auth.network){const n=$('#securityNotice');n.classList.remove('hidden');n.textContent=auth.password_required?'Network sharing is on. Password protection is enabled. Use a trusted LAN.':'Network sharing is on with no password; anyone on that network can manage this project. Add '+auth.password_file+' and restart to require a password.'}if(auth.password_required){if(password){$('#passwordInput').value=password;await unlock()}else $('#login').classList.remove('hidden')}else{password='';sessionStorage.removeItem('ragPassword');$('#login').classList.add('hidden');$('#app').style.display='grid';await refreshState()}}catch(e){$('#loginError').textContent='Could not connect to Local RAG Studio.'}}startApp()
</script></body></html>'''

def config_paths():
    config_dir = Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "rag-manager"
    config_file = config_dir / "config.json"
    try:
        config = json.loads(config_file.read_text(encoding="utf-8"))
    except Exception:
        config = {}
    source = str(config.get("source_dir", ""))
    workspace = str(Path(config.get("workspace_root", Path.home() / "rag-workspace")).expanduser())
    if source:
        # Match Bash basename|tr naming, including basename's newline becoming `_`.
        name = re.sub(r"[^A-Za-z0-9._-]+", "_", Path(source).name + "\n") or "default"
    else:
        name = "default"
    project = Path(workspace) / "projects" / name
    index = project / "index"
    try:
        manifest = json.loads((index / "manifest.json").read_text(encoding="utf-8"))
    except Exception:
        manifest = {}
    try:
        settings = json.loads((project / "config" / "ingestion.json").read_text(encoding="utf-8"))
    except Exception:
        settings = {}
    backups = sorted(project.joinpath("reports").glob("index-backup-*.tar.gz"), reverse=True)
    return config, source, Path(workspace), project, index, manifest, settings, backups

def get_state():
    config, source, workspace, project, index, manifest, settings, backups = config_paths()
    venv_python = workspace / "venv" / "bin" / "python"
    try:
        installed = subprocess.run([str(venv_python), "-c", "import importlib.metadata as m; print(','.join(d.metadata['Name'].lower() for d in m.distributions() if d.metadata.get('Name')))"], capture_output=True, text=True, timeout=12).stdout.strip().lower().split(",") if venv_python.exists() else []
    except Exception:
        installed = []
    system_ready = all(__import__("shutil").which(x) for x in ("python3", "git", "curl"))
    return {
        "source": source if source and Path(source).is_dir() else "",
        "source_exists": bool(source and Path(source).is_dir()),
        "workspace": str(workspace), "project": str(project),
        "index_ready": bool(manifest.get("chunks")),
        "files": len(manifest.get("files", {})), "chunks": len(manifest.get("chunks", [])),
        "venv_ready": venv_python.exists(), "system_ready": system_ready,
        "torch_ready": "torch" in installed, "rag_ready": "sentence-transformers" in installed and "chromadb" in installed,
        "opencode_ready": bool(shutil.which("opencode") or (Path.home() / ".opencode" / "bin" / "opencode").exists()),
        "settings": settings, "backups": [{"name": p.name, "path": str(p)} for p in backups],
    }

ALLOWED_ACTIONS = {
    "source-set", "quick-inventory", "deep-inventory", "audit", "setup-system",
    "setup-venv", "setup-torch", "setup-rag", "setup-opencode", "gpu", "dependencies", "scan",
    "preview", "ingest", "rebuild", "search", "stats", "settings-save", "backup",
    "restore", "connect", "disconnect", "delete-index", "open-project", "open-shell",
}

def run_job(job_id, action, payload):
    with ACTION_LOCK:
        with JOBS_LOCK:
            JOBS[job_id]["status"] = "running"
            JOBS[job_id]["started_at"] = time.time()
    command = ["bash", str(SCRIPT), "--web-action", action, "--web-payload", json.dumps(payload, ensure_ascii=False)]
    env = os.environ.copy()
    env["TERM"] = "dumb"
    env["PYTHONUNBUFFERED"] = "1"
    env["PIP_PROGRESS_BAR"] = "on"
    try:
        needs_password = action == "setup-system" and os.geteuid() != 0
        proc = subprocess.Popen(command, stdin=subprocess.PIPE if needs_password else subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0, env=env)
        with JOBS_LOCK:
            JOBS[job_id]["stdin"] = proc.stdin if needs_password else None
        selector = selectors.DefaultSelector()
        selector.register(proc.stdout, selectors.EVENT_READ)
        decoder = codecs.getincrementaldecoder("utf-8")("replace")
        while selector.get_map():
            for key, _ in selector.select(timeout=0.25):
                chunk = os.read(key.fileobj.fileno(), 4096)
                if not chunk:
                    selector.unregister(key.fileobj)
                    continue
                text = decoder.decode(chunk).replace("\r\n", "\n").replace("\r", "\n")
                if text:
                    with JOBS_LOCK:
                        job = JOBS[job_id]
                        job["output"] = (job["output"] + text)[-60000:]
                        job["current_line"] = job["output"].rsplit("\n", 1)[-1][-300:]
                        job["updated_at"] = time.time()
        final_text = decoder.decode(b"", final=True)
        if final_text:
            with JOBS_LOCK:
                job = JOBS[job_id]
                job["output"] = (job["output"] + final_text)[-60000:]
                job["current_line"] = job["output"].rsplit("\n", 1)[-1][-300:]
                job["updated_at"] = time.time()
        selector.close()
        proc.stdout.close()
        if proc.stdin:
            proc.stdin.close()
        code = proc.wait()
        with JOBS_LOCK:
            JOBS[job_id]["stdin"] = None
            JOBS[job_id]["exit_code"] = code
            JOBS[job_id]["status"] = "done"
    except Exception as exc:
        with JOBS_LOCK:
            JOBS[job_id]["error"] = str(exc)
            JOBS[job_id]["status"] = "error"

class Handler(BaseHTTPRequestHandler):
    server_version = "LocalRAGStudio/1.0"
    def log_message(self, fmt, *args):
        sys.stderr.write("[web] " + (fmt % args) + "\n")
    def send_json(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def authorized(self):
        if not PASSWORD:
            return True
        supplied = self.headers.get("X-RAG-Password", "")
        return hmac.compare_digest(supplied, PASSWORD)
    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/":
            body = HTML.encode()
            self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:")
            self.send_header("X-Content-Type-Options", "nosniff"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body); return
        if path == "/api/auth":
            self.send_json(200, {"password_required": bool(PASSWORD), "password_file": str(PASSWORD_FILE), "network": NETWORK}); return
        if not self.authorized(): self.send_json(401, {"error": "Password required"}); return
        if path == "/api/state": self.send_json(200, get_state()); return
        if path == "/api/settings":
            state = get_state(); self.send_json(200, {"settings": state["settings"]}); return
        if path.startswith("/api/job/"):
            job_id = path.rsplit("/", 1)[-1]
            with JOBS_LOCK:
                job = JOBS.get(job_id)
                if job:
                    # stdin is a live pipe and must never be exposed in JSON.
                    public_job = {key: value for key, value in job.items() if key != "stdin"}
            if not job: self.send_json(404, {"error": "Job not found"}); return
            self.send_json(200, public_job); return
        self.send_json(404, {"error": "Not found"})
    def do_POST(self):
        if not self.authorized(): self.send_json(401, {"error": "Password required"}); return
        request_path = urlparse(self.path).path
        if request_path.startswith("/api/job/") and request_path.endswith("/sudo-password"):
            origin = self.headers.get("Origin", "")
            local_origins = {f"http://localhost:{PORT}", f"http://127.0.0.1:{PORT}"}
            if origin not in local_origins:
                self.send_json(403, {"error": "For safety, sudo passwords are accepted only from the local frontend. Open http://localhost:" + str(PORT)}); return
            job_id = request_path.split("/")[3]
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if length < 2 or length > 4096: raise ValueError("Password request is invalid")
                password = json.loads(self.rfile.read(length)).get("password", "")
                if not isinstance(password, str) or not password or "\n" in password or "\r" in password: raise ValueError("Enter a valid Linux password")
                with JOBS_LOCK:
                    job = JOBS.get(job_id)
                    pipe = job.get("stdin") if job else None
                    if not pipe or job.get("status") != "running": raise ValueError("This setup job is no longer waiting for a password")
                    pipe.write((password + "\n").encode())
                    pipe.flush()
                self.send_json(200, {"ok": True})
            except Exception as exc:
                self.send_json(400, {"error": str(exc)})
            return
        if request_path != "/api/action": self.send_json(404, {"error": "Not found"}); return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 2 or length > MAX_BODY: raise ValueError("Request body is empty or too large")
            data = json.loads(self.rfile.read(length))
            action = data.get("action"); payload = data.get("payload", {})
            if action not in ALLOWED_ACTIONS or not isinstance(payload, dict): raise ValueError("Unsupported action or invalid payload")
            if action == "setup-system":
                allowed_origins = {f"http://localhost:{PORT}", f"http://127.0.0.1:{PORT}"}
                if self.headers.get("Origin", "") not in allowed_origins:
                    raise PermissionError("System setup requires the local page. Open http://localhost:" + str(PORT) + " on this computer.")
            if action in ("rebuild", "delete-index") and payload.get("confirm") not in ("REBUILD", "DELETE INDEX"):
                raise ValueError("Confirmation is required")
            if action == "restore" and payload.get("confirm") != "RESTORE": raise ValueError("Confirmation is required")
            if action == "disconnect" and payload.get("confirm") != "DISCONNECT": raise ValueError("Confirmation is required")
        except Exception as exc:
            self.send_json(400, {"error": str(exc)}); return
        job_id = secrets.token_hex(8)
        with JOBS_LOCK: JOBS[job_id] = {"id": job_id, "status": "queued", "output": "", "current_line": "", "started_at": time.time(), "updated_at": time.time(), "exit_code": None, "error": "", "stdin": None}
        threading.Thread(target=run_job, args=(job_id, action, payload), daemon=True).start()
        self.send_json(202, {"id": job_id})

def configure_wsl_lan():
    """Best-effort WSL LAN forwarding, limited to the local subnet and app port."""
    if not NETWORK or not Path("/proc/version").exists() or "microsoft" not in Path("/proc/version").read_text(errors="ignore").lower():
        return {"configured": False, "reason": "not-needed"}
    powershell = shutil.which("powershell.exe") or shutil.which("pwsh.exe")
    if not powershell:
        return {"configured": False, "reason": "Windows PowerShell interop is unavailable"}
    mode = "nat"
    wslinfo = shutil.which("wslinfo")
    if wslinfo:
        try:
            detected = subprocess.run([wslinfo, "--networking-mode"], capture_output=True, text=True, timeout=4).stdout.strip().lower()
            if detected:
                mode = detected
        except Exception:
            pass
    try:
        route = subprocess.run(["ip", "-4", "route", "get", "1.1.1.1"], capture_output=True, text=True, timeout=4).stdout if shutil.which("ip") else ""
        match = re.search(r"\bsrc\s+(\d{1,3}(?:\.\d{1,3}){3})", route)
        if not match:
            candidates = subprocess.run(["hostname", "-I"], capture_output=True, text=True, timeout=4).stdout.split()
            candidate = next((x for x in candidates if "." in x and not x.startswith("127.")), "")
            match = re.fullmatch(r"(\d{1,3}(?:\.\d{1,3}){3})", candidate) if candidate else None
        if not match:
            raise RuntimeError("Could not determine the WSL IPv4 address")
        wsl_ip = str(ipaddress.IPv4Address(match.group(1)))
    except Exception as exc:
        return {"configured": False, "reason": str(exc), "mode": mode}

    rule_name = f"LocalRAGStudio{PORT}"
    if mode == "mirrored":
        check = f"if (Get-NetFirewallHyperVRule -Name '{rule_name}' -ErrorAction SilentlyContinue) {{ exit 0 }} else {{ exit 1 }}"
        setup = f"""$ErrorActionPreference='Stop'
Get-NetFirewallHyperVRule -Name '{rule_name}' -ErrorAction SilentlyContinue | Remove-NetFirewallHyperVRule -ErrorAction SilentlyContinue
New-NetFirewallHyperVRule -Name '{rule_name}' -DisplayName 'Local RAG Studio TCP {PORT} (local subnet)' -Direction Inbound -VMCreatorId '{{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}}' -Protocol TCP -LocalPorts '{PORT}' -RemoteAddresses 'LocalSubnet' -Action Allow | Out-Null
"""
    else:
        pattern = rf"0\.0\.0\.0\s+{PORT}\s+{re.escape(wsl_ip)}\s+{PORT}"
        check = f"$proxy=netsh.exe interface portproxy show v4tov4 | Out-String; if (($proxy -match '{pattern}') -and (Get-NetFirewallRule -Name '{rule_name}' -ErrorAction SilentlyContinue)) {{ exit 0 }} else {{ exit 1 }}"
        setup = f"""$ErrorActionPreference='Stop'
Get-NetFirewallRule -Name '{rule_name}' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule -Name '{rule_name}' -DisplayName 'Local RAG Studio TCP {PORT} (local subnet)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort '{PORT}' -RemoteAddress LocalSubnet -Profile Any | Out-Null
netsh.exe interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport={PORT} 2>$null | Out-Null
netsh.exe interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport={PORT} connectaddress={wsl_ip} connectport={PORT} | Out-Null
if ($LASTEXITCODE -ne 0) {{ throw 'Windows port forwarding could not be configured.' }}
"""
    def encoded(script):
        return base64.b64encode(script.encode("utf-16le")).decode("ascii")
    try:
        existing = subprocess.run([powershell, "-NoProfile", "-Command", check], capture_output=True, text=True, timeout=12)
        if existing.returncode != 0:
            print("Windows may ask for permission to allow this app port from your local subnet.")
            inner = encoded(setup)
            outer = f"$p=Start-Process -FilePath powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile -EncodedCommand {inner}'; exit $p.ExitCode"
            result = subprocess.run([powershell, "-NoProfile", "-Command", outer], capture_output=True, text=True, timeout=180)
            if result.returncode != 0:
                return {"configured": False, "reason": "Windows network permission was declined or setup failed", "mode": mode}
        ip_query = "$ips=Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred | Where-Object { $_.InterfaceAlias -notmatch 'Loopback|WSL|vEthernet' -and $_.IPAddress -match '^(10\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)' } | Select-Object -ExpandProperty IPAddress; $ips -join ','"
        ips = subprocess.run([powershell, "-NoProfile", "-Command", ip_query], capture_output=True, text=True, timeout=12).stdout.strip().replace("\r", "")
        address_line = ips.splitlines()[-1] if ips.splitlines() else ""
        return {"configured": True, "mode": mode, "wsl_ip": wsl_ip, "windows_ips": [x for x in address_line.split(",") if x]}
    except Exception as exc:
        return {"configured": False, "reason": str(exc), "mode": mode}

class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

try:
    server = Server((HOST, PORT), Handler)
except OSError as exc:
    print(f"Cannot start web frontend at {HOST}:{PORT}: {exc}", file=sys.stderr); sys.exit(1)
lan_result = configure_wsl_lan()
print("Local RAG Studio is running.")
print(f"Local URL: http://localhost:{PORT}")
print(f"Bound to: {HOST}:{PORT}")
print(f"Password protection: {'enabled' if PASSWORD else 'disabled'}")
print(f"Password file: {PASSWORD_FILE}")
if PASSWORD:
    print("Password loaded from password.txt. Restart the manager after changing that file.")
else:
    print("No password is configured. Add one line to password.txt beside this script, then restart to enable login.")
print("Keep this terminal running while using the web UI. Press Ctrl+C to stop it.")
if HOST in ("0.0.0.0", "::"):
    try:
        addresses = sorted(set(socket.gethostbyname_ex(socket.gethostname())[2]))
        print("WSL/server addresses: " + ", ".join(f"http://{addr}:{PORT}" for addr in addresses if not addr.startswith("127.")))
    except Exception:
        print("From another device, open http://<this-machine-or-WSL-IP>:" + str(PORT))
    print("Use this only on a trusted network; do not expose this HTTP service to the public internet.")
    if not PASSWORD:
        print("WARNING: no password.txt is present; anyone who can reach this port can manage this RAG project.")
    if lan_result.get("configured"):
        urls = [f"http://{addr}:{PORT}" for addr in lan_result.get("windows_ips", [])]
        print("Windows LAN URLs: " + (", ".join(urls) if urls else "check the Windows network IPv4 address with ipconfig"))
        print(f"WSL networking mode: {lan_result.get('mode')} (Windows local-subnet forwarding/firewall is set for port {PORT}.)")
        print("The Windows rule persists so future --network launches need no extra setup; the page is only served while this process runs.")
    elif lan_result.get("reason") not in (None, "not-needed"):
        print("Automatic WSL LAN setup did not complete: " + lan_result["reason"])
        print("The web app is still running; Windows may need LAN port forwarding/firewall access for this port.")
try:
    server.serve_forever(poll_interval=0.5)
except KeyboardInterrupt:
    print("\nStopping Local RAG Studio…")
finally:
    server.server_close()
