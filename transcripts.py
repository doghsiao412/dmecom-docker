"""Call transcripts made by a helper Mac (Apple on-device speech) and stored on the NAS.

The helper asks for work, downloads the backed-up PCM, transcribes it and sends
the timed segments back. Requested calls go first, then the newest calls.
Transcripts live in archive.sqlite next to the recordings they belong to.
"""
import datetime as dt
import hmac
import json
import re
import secrets
from pathlib import Path

SCHEMA='''CREATE TABLE IF NOT EXISTS transcripts(day TEXT, key TEXT, version TEXT, status TEXT, text TEXT, segments TEXT,
engine TEXT, worker TEXT, requested TEXT, lease_until TEXT, updated TEXT, error TEXT, attempts INTEGER DEFAULT 0, PRIMARY KEY(day,key))'''
LEASE=dt.timedelta(minutes=15)
MAX_SEGMENTS=5000
MAX_TEXT=200000
# Recordings that are backed up and have audio to transcribe.
READY="r.saved_version=r.version AND r.pcm IS NOT NULL AND coalesce(json_extract(r.row_json,'$.RecTime'),0)>0"
# Done for the current version of the recording.
DONE_SQL="EXISTS(SELECT 1 FROM transcripts t WHERE t.day=recordings.day AND t.key=recordings.key AND t.version=recordings.version AND t.status='done'"
TEXT_SQL="(SELECT t.text FROM transcripts t WHERE t.day=recordings.day AND t.key=recordings.key AND t.version=recordings.version AND t.status='done') AS transcript"

def now():return dt.datetime.now().replace(microsecond=0)
def stamp(value):return value.isoformat(timespec='seconds')

def like_pattern(text):
    return '%'+text.replace('\\','\\\\').replace('%','\\%').replace('_','\\_')+'%'

def content_clause(text):
    """Filter recordings whose finished transcript contains text."""
    return DONE_SQL+" AND t.text LIKE ? ESCAPE '\\')",[like_pattern(text)]

def snippet(text,query,width=28):
    if not text:return ''
    i=text.lower().find(query.lower()) if query else -1
    if i<0:return text[:width*2]+('…' if len(text)>width*2 else '')
    start=max(0,i-width);end=min(len(text),i+len(query)+width)
    return ('…' if start else '')+text[start:end]+('…' if end<len(text) else '')

def clean_segments(segments):
    if not isinstance(segments,list) or len(segments)>MAX_SEGMENTS:raise ValueError('逐字稿段落格式無效')
    out=[];total=0
    for s in segments:
        if not isinstance(s,dict):raise ValueError('逐字稿段落格式無效')
        text=s.get('text');start=s.get('start');end=s.get('end',start)
        if not isinstance(text,str) or not all(isinstance(v,(int,float)) and not isinstance(v,bool) for v in (start,end)):raise ValueError('逐字稿段落格式無效')
        if not 0<=start<=86400 or not start<=end<=86400:raise ValueError('逐字稿時間超出範圍')
        text=''.join(ch for ch in text if ch in '\n\t' or ord(ch)>=32).strip()
        text=re.sub(r'\s+([，。？！、；：」）])',r'\1',text)
        total+=len(text)
        if total>MAX_TEXT:raise ValueError('逐字稿過長')
        speaker=s.get('speaker')
        if speaker is not None and (not isinstance(speaker,str) or not 0<len(speaker.strip())<=12):raise ValueError('說話者標籤格式無效')
        if text:out.append(dict(start=round(start,2),end=round(end,2),text=text,**({'speaker':speaker.strip()} if speaker else {})))
    return sorted(out,key=lambda s:s['start'])

def plain_text(segments):
    """Searchable and exported text; one line per speaker turn when speakers are known."""
    def join(parts):return ''.join(t if t[-1:] in '。？！，、；：.?!,' else t+' ' for t in parts).strip()
    if not any('speaker' in s for s in segments):return join([s['text'] for s in segments])
    lines=[]
    for s in segments:
        who=s.get('speaker','?')
        if lines and lines[-1][0]==who:lines[-1][1].append(s['text'])
        else:lines.append((who,[s['text']]))
    return '\n'.join(who+'：'+join(parts) for who,parts in lines)

class Transcripts:
    def __init__(self,archive,root):
        self.archive=archive;self.root=Path(root)
        with archive.db() as db:db.execute(SCHEMA)
        self.token_file=self.root/'transcriber.json'
    def token(self):
        try:return json.loads(self.token_file.read_text())['token']
        except (OSError,ValueError,KeyError):
            token=secrets.token_urlsafe(32);self.token_file.write_text(json.dumps(dict(token=token)));self.token_file.chmod(0o600);return token
    def authorized(self,header):
        if not header or not header.startswith('Bearer '):return False
        return hmac.compare_digest(header[7:].strip().encode(),self.token().encode())

    def touch(self,worker,engine=''):
        worker=str(worker or 'mac')[:80];engine=str(engine or '')[:80]
        self.archive.set('transcriber_seen',dict(worker=worker,at=stamp(now()),**({'engine':engine} if engine else {})))
        return worker

    def claim(self,worker,limit=1,engine=''):
        """Hand out calls to transcribe. When the helper names its engine, finished
        transcripts from an older engine come last, after every untranscribed call;
        they stay visible (status done) while being redone."""
        if not 1<=limit<=10:raise ValueError('一次最多領取 10 筆')
        engine=str(engine or '')[:80];worker=self.touch(worker,engine);moment=now()
        with self.archive.db() as db:
            db.execute('BEGIN IMMEDIATE')
            rows=db.execute('''SELECT r.day,r.key,r.version,r.pcm,json_extract(r.row_json,'$.RecTime') AS seconds FROM recordings r
                LEFT JOIN transcripts t ON t.day=r.day AND t.key=r.key
                WHERE '''+READY+''' AND (t.key IS NULL OR t.version IS NOT r.version OR t.status='queued' OR (t.status='working' AND t.lease_until<?)
                    OR (?!='' AND t.status='done' AND coalesce(t.engine,'')!=? AND coalesce(t.lease_until,'')<?))
                ORDER BY (t.status='queued' AND t.version IS r.version) DESC, (t.status='done' AND t.version IS r.version), t.requested, json_extract(r.row_json,'$.timestamp') DESC, r.key LIMIT ?''',
                (stamp(moment),engine,engine,stamp(moment),limit)).fetchall()
            out=[]
            for r in rows:
                stale=db.execute("SELECT 1 FROM transcripts WHERE day=? AND key=? AND status='done' AND version=?",(r['day'],r['key'],r['version'])).fetchone()
                if stale:
                    db.execute('UPDATE transcripts SET worker=?,lease_until=? WHERE day=? AND key=?',(worker,stamp(moment+LEASE),r['day'],r['key']))
                    out.append(dict(day=r['day'],key=r['key'],version=r['version'],seconds=r['seconds']));continue
                db.execute('''INSERT INTO transcripts(day,key,version,status,worker,lease_until,updated) VALUES(?,?,?,'working',?,?,?)
                    ON CONFLICT(day,key) DO UPDATE SET version=excluded.version,status='working',worker=excluded.worker,lease_until=excluded.lease_until,updated=excluded.updated''',
                    (r['day'],r['key'],r['version'],worker,stamp(moment+LEASE),stamp(moment)))
                out.append(dict(day=r['day'],key=r['key'],version=r['version'],seconds=r['seconds']))
        return out

    def _current(self,db,day,key,version):
        r=db.execute('SELECT version FROM recordings WHERE day=? AND key=?',(day,key)).fetchone()
        if not r:raise ValueError('找不到這筆錄音')
        if r['version']!=version:raise ValueError('錄音已更新，請重新領取')

    def submit(self,day,key,version,segments,engine='',worker=''):
        dt.date.fromisoformat(day);segments=clean_segments(segments)
        text=plain_text(segments)
        with self.archive.db() as db:
            db.execute('BEGIN IMMEDIATE');self._current(db,day,key,version)
            db.execute('''INSERT INTO transcripts(day,key,version,status,text,segments,engine,worker,updated) VALUES(?,?,?,'done',?,?,?,?,?)
                ON CONFLICT(day,key) DO UPDATE SET version=excluded.version,status='done',text=excluded.text,segments=excluded.segments,engine=excluded.engine,
                worker=excluded.worker,updated=excluded.updated,lease_until=NULL,requested=NULL,error=NULL''',
                (day,key,version,text,json.dumps(segments,ensure_ascii=False),str(engine)[:80],str(worker)[:80],stamp(now())))
        return len(segments)

    def fail(self,day,key,version,error,worker=''):
        dt.date.fromisoformat(day)
        with self.archive.db() as db:
            db.execute('BEGIN IMMEDIATE');self._current(db,day,key,version)
            t=db.execute('SELECT status FROM transcripts WHERE day=? AND key=?',(day,key)).fetchone()
            if t and t['status']=='done':
                # Redoing an older transcript failed: keep the old one and try again in a week.
                db.execute('UPDATE transcripts SET lease_until=?,error=? WHERE day=? AND key=?',(stamp(now()+dt.timedelta(days=7)),str(error)[:300],day,key));return
            db.execute('''UPDATE transcripts SET status='failed',error=?,worker=?,updated=?,lease_until=NULL,requested=NULL,attempts=coalesce(attempts,0)+1 WHERE day=? AND key=?''',
                       (str(error)[:300],str(worker)[:80],stamp(now()),day,key))

    def request(self,day,key):
        """Move one call to the front of the queue (also retries a failed one)."""
        dt.date.fromisoformat(day)
        with self.archive.db() as db:
            db.execute('BEGIN IMMEDIATE')
            r=db.execute('SELECT r.version FROM recordings r WHERE r.day=? AND r.key=? AND '+READY,(day,key)).fetchone()
            if not r:raise ValueError('這筆錄音尚未備份完成或沒有音檔')
            t=db.execute('SELECT status,version FROM transcripts WHERE day=? AND key=?',(day,key)).fetchone()
            if t and t['version']==r['version'] and t['status'] in ('done','working'):return t['status']
            db.execute('''INSERT INTO transcripts(day,key,version,status,requested,updated) VALUES(?,?,?,'queued',?,?)
                ON CONFLICT(day,key) DO UPDATE SET version=excluded.version,status='queued',requested=excluded.requested,updated=excluded.updated,error=NULL''',
                (day,key,r['version'],stamp(now()),stamp(now())))
        return 'queued'

    def get(self,day,key):
        dt.date.fromisoformat(day)
        with self.archive.db() as db:
            r=db.execute('SELECT r.version AS current,('+READY+') AS ready FROM recordings r WHERE r.day=? AND r.key=?',(day,key)).fetchone()
            if not r:raise ValueError('找不到這筆錄音')
            t=db.execute('SELECT * FROM transcripts WHERE day=? AND key=?',(day,key)).fetchone()
        if not t or t['version']!=r['current']:
            return dict(status='pending' if r['ready'] else 'unavailable',segments=[])
        status=t['status']
        if status=='working' and (t['lease_until'] or '')<stamp(now()):status='pending'
        return dict(status=status,segments=json.loads(t['segments']) if status=='done' and t['segments'] else [],engine=t['engine'],
                    updated=t['updated'],error=t['error'] if status=='failed' else None,requested=t['requested'])

    def progress(self):
        with self.archive.db() as db:
            ready=db.execute('SELECT count(*) FROM recordings r WHERE '+READY).fetchone()[0]
            counts={k:v for k,v in db.execute('''SELECT t.status,count(*) FROM transcripts t JOIN recordings r ON r.day=t.day AND r.key=t.key AND r.version=t.version
                WHERE '''+READY+' GROUP BY t.status')}
            failed=[dict(x) for x in db.execute('''SELECT t.day,t.key,t.error,t.updated,json_extract(r.row_json,'$.timestamp') AS timestamp,json_extract(r.row_json,'$.PhoneNumber') AS phone
                FROM transcripts t JOIN recordings r ON r.day=t.day AND r.key=t.key AND r.version=t.version WHERE t.status='failed' ORDER BY t.updated DESC LIMIT 50''')]
        seen=self.archive.get('transcriber_seen')
        outdated=0
        if seen and seen.get('engine'):
            with self.archive.db() as db:
                outdated=db.execute('''SELECT count(*) FROM transcripts t JOIN recordings r ON r.day=t.day AND r.key=t.key AND r.version=t.version
                    WHERE '''+READY+" AND t.status='done' AND coalesce(t.engine,'')!=?",(seen['engine'],)).fetchone()[0]
        return dict(outdated=outdated,ready=ready,done=counts.get('done',0),failed=counts.get('failed',0),queued=counts.get('queued',0),working=counts.get('working',0),
                    remaining=max(0,ready-counts.get('done',0)-counts.get('failed',0)),seen=seen,failed_items=failed)
