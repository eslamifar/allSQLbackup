import os,tempfile,subprocess,urllib.request,urllib.error,time,json,pathlib
with tempfile.TemporaryDirectory() as d:
    env=dict(os.environ,DataRoot=d, ControlPort='15817',ASPNETCORE_ENVIRONMENT='Production')
    with open(d+'/smoke.log','w') as log:
        proc=subprocess.Popen(['dotnet','src/AllSqlBackup.Web/bin/'+os.environ.get('CONFIGURATION','Debug')+'/net10.0/AllSqlBackup.Web.dll'],env=env,stdout=log,stderr=log)
        try:
            def request(path, data=None, key=None, host=None):
                headers={}
                if data is not None: headers['Content-Type']='application/json'
                if key is not None: headers['X-Backup-Key']=key
                if host: headers['Host']=host
                req=urllib.request.Request('http://127.0.0.1:15817'+path,data=json.dumps(data).encode() if data is not None else None,headers=headers)
                try:
                    with urllib.request.urlopen(req,timeout=4) as r: return r.status,r.read()
                except urllib.error.HTTPError as e: return e.code,e.read()
            for _ in range(60):
                if proc.poll() is not None: raise RuntimeError('Preview exited')
                try:
                    if b'allSQLbackup' in request('/')[1]: break
                except urllib.error.URLError: pass
                time.sleep(.15)
            else: raise RuntimeError('UI did not start')
            assert request('/app.js')[0]==200
            assert request('/api/jobs')[0]==401
            assert request('/',host='example.invalid')[0]==400
            key=pathlib.Path(d,'control.token').read_text()
            draft={'name':'Smoke','source':{'engine':'sqlserver','host':'127.0.0.1','port':1,'user':'test','password':'sentinel-lab-only','integrated':False,'trustServerCertificate':False},
                   'databases':['disposable'],'times':['02:00'],'timeZone':'Asia/Tehran','method':'copy-only','compression':'zip',
                   'destination':{'kind':'local','path':d+'/destination','user':None,'password':None,'allowPlainFtp':False},'sqlServerStagingPath':None}
            status, body=request('/api/jobs',draft,key)
            assert status==200 and b'sentinel-lab-only' not in body,(status,body)
            j=json.loads(body); assert not j['enabled']
            assert request('/api/jobs/'+j['id']+'/run',{},key)[0]==202
            for _ in range(95):
                listing=json.loads(request('/api/jobs',key=key)[1])
                if listing[0]['lastRun']: break
                time.sleep(.2)
            else: raise RuntimeError('did not record run')
            assert listing[0]['lastRun']['success'] is False
            assert listing[0]['lastRun']['delivered']==[]
            assert not pathlib.Path(d,'destination').exists()
            print('PASS: loopback UI, hostile Host rejected, unauthenticated API rejected, paused job and scrubbed API, failed database backup recorded without delivery.')
        finally:
            proc.terminate();proc.wait(timeout=10)
