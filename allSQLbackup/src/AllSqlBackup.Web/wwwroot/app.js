"use strict";
const el = id => document.getElementById(id);
const value = id => el(id).value;
const tick = id => el(id).checked;
let key = "";
const status = s => { el("status").textContent = s; };
async function api(url, data) {
  const options = {headers: {"X-Backup-Key": key}};
  if (data !== undefined) {
    options.method = "POST";
    options.headers["Content-Type"] = "application/json";
    options.body = JSON.stringify(data);
  }
  const r = await fetch(url,options);
  const content = r.headers.get("content-type") || "";
  const result = content.includes("application/json") ? await r.json() : null;
  if (!r.ok) throw new Error(result?.error || (r.status === 401 ? "کلید محلی معتبر نیست." : "درخواست موفق نشد: " + r.status));
  return result;
}
const source = () => ({engine:value("engine"),host:value("host"),port:Number(value("port")),user:value("user"),
  password:value("password"),integrated:tick("integrated"),trustServerCertificate:tick("trust")});
const on = (id,event,action) => el(id).addEventListener(event,async e => {
  e.preventDefault(); try { await action(e); } catch (error) {status(error.message);}
});
function node(tag,text){const x=document.createElement(tag);x.textContent=text;return x;}
async function jobs(){
  const data = await api("/api/jobs");
  el("jobs").replaceChildren();
  for(const j of data){
    const row=node("article","");
    row.append(node("strong",j.name),node("p",j.engine+" · "+j.databases.join("، ")+" · "+j.times.join("، ")+" "+j.timeZone));
    if(j.lastRun) row.append(node("p",(j.lastRun.success ? "موفق: " : "ناموفق: ")+j.lastRun.detail+" "+new Date(j.lastRun.finished).toLocaleString()));
    else row.append(node("p","هنوز اجرای ثبت‌شده ندارد."));
    const button = (label, action) => {
      const b=node("button",label); b.type="button";
      b.addEventListener("click",async()=>{try{await action();}catch(e){status(e.message);}});row.append(b);
    };
    button(j.enabled?"توقف زمان‌بندی":"فعال کردن زمان‌بندی",async()=>{ await api("/api/jobs/"+j.id+"/enabled",{enabled:!j.enabled});await jobs(); });
    button("اجرای آزمایشی",async()=>{await api("/api/jobs/"+j.id+"/run",{});status("Job وارد صف شد. بعد از پایان، نتیجه را به‌روزرسانی کنید.");});
    el("jobs").append(row);
  }
}
on("load","click",async()=>{key=value("key").trim();await jobs();el("key").value="";el("panel").hidden=false;status("");});
on("refresh","click",jobs);
on("engine","change",()=>{const sql=value("engine")==="sqlserver";el("port").value=sql?"1433":"3306";if(!sql){el("integrated").checked=false;}el("method").value="full";el("dbs").replaceChildren();});
for(const id of ["host","port","user","password","integrated","trust"])
  el(id).addEventListener("input",()=>el("dbs").replaceChildren());
on("discover","click",async()=>{const names=await api("/api/databases",source());el("dbs").replaceChildren();for(const n of names){const label=node("label","");const input=document.createElement("input");input.type="checkbox";input.value=n;label.append(input,document.createTextNode(n));el("dbs").append(label);}status(names.length+" دیتابیس پیدا شد.");});
on("job","submit",async()=>{const config={name:value("name"),source:source(),databases:[...el("dbs").querySelectorAll(":checked")].map(x=>x.value),
  times:value("times").split(/[,،]/).map(x=>x.trim()).filter(Boolean),timeZone:value("zone"),method:value("method"),compression:value("compression"),
  destination:{kind:value("dest"),path:value("path"),user:value("destuser"),password:value("destpass"),allowPlainFtp:tick("plain")},
  sqlServerStagingPath:value("sqlstage")||null};
  await api("/api/jobs",config);el("password").value="";el("destpass").value="";await jobs();status("Job غیرفعال ذخیره شد؛ اول اجرای آزمایشی را بررسی کنید.");});
