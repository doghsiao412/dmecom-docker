"""Transcript queue, helper API, search and export (NAS data only, no device)."""
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from http.server import ThreadingHTTPServer
import recording_query
from test_recording_query import populate
from transcripts import Transcripts, clean_segments, snippet

SEGMENTS = [dict(start=0.8, end=5.0, text='您好，這裡是維修中心'), dict(start=6.0, end=9.5, text='平板已經停產，可以退款')]

def backed_up(root):
    archive = populate(root)
    with archive.db() as db:
        db.execute("UPDATE recordings SET saved_version=version, pcm='pcm/'||key||'.wav' WHERE json_extract(row_json,'$.has_audio')=1")
    return archive

class QueueTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory(); self.addCleanup(td.cleanup)
        self.archive = backed_up(td.name); self.t = Transcripts(self.archive, td.name)

    def test_newest_first_and_requested_jump_the_queue(self):
        # Recorded calls with audio: keys 0 (09-30), 1 (10-01), 2 (10-01 21:30).
        self.assertEqual([i['key'] for i in self.t.claim('mac', 1)], ['2'])
        self.assertEqual(self.t.request('2026-09-30', '0'), 'queued')
        self.assertEqual([i['key'] for i in self.t.claim('mac', 5)], ['0', '1'])
        self.assertEqual(self.t.claim('mac', 5), [])  # all leased
        with self.assertRaisesRegex(ValueError, '尚未備份'): self.t.request('2026-10-02', '3')  # missed call, no audio

    def test_submit_fail_and_progress(self):
        item = self.t.claim('mac', 1)[0]
        self.assertEqual(self.t.submit(item['day'], item['key'], item['version'], SEGMENTS + [dict(start=10, end=11, text='  ')], 'apple', 'air'), 2)
        got = self.t.get(item['day'], item['key'])
        self.assertEqual((got['status'], len(got['segments']), got['engine']), ('done', 2, 'apple'))
        other = self.t.claim('mac', 1)[0]
        with self.assertRaisesRegex(ValueError, '錄音已更新'): self.t.submit(other['day'], other['key'], 'old', SEGMENTS)
        self.t.fail(other['day'], other['key'], other['version'], 'no speech model')
        self.assertEqual(self.t.get(other['day'], other['key'])['status'], 'failed')
        p = self.t.progress()
        self.assertEqual((p['ready'], p['done'], p['failed'], p['remaining']), (3, 1, 1, 1))
        self.assertEqual(p['failed_items'][0]['error'], 'no speech model')
        self.assertEqual(p['seen']['worker'], 'mac')
        # A failed call is not handed out again until someone asks for it.
        self.assertEqual([i['key'] for i in self.t.claim('mac', 5)], ['0'] if other['key'] != '0' else ['1'])
        self.assertEqual(self.t.request(other['day'], other['key']), 'queued')

    def test_speakers_and_redo_of_older_engine(self):
        first = self.t.claim('mac', 3)
        for item in first: self.t.submit(item['day'], item['key'], item['version'], SEGMENTS, 'v1')
        self.assertEqual(self.t.claim('mac', 5, engine='v1'), [])  # same engine: nothing to redo
        redo = self.t.claim('mac', 1, engine='v2')[0]
        self.assertEqual(self.t.get(redo['day'], redo['key'])['status'], 'done')  # old text stays visible
        speakers = [dict(start=0, end=2, text='歡迎來電', speaker='宣告'), dict(start=2, end=4, text='您好，', speaker='A'),
                    dict(start=4, end=6, text='維修中心', speaker='A'), dict(start=6, end=8, text='我想問手錶', speaker='B')]
        self.t.submit(redo['day'], redo['key'], redo['version'], speakers, 'v2')
        got = self.t.get(redo['day'], redo['key'])
        self.assertEqual([x['speaker'] for x in got['segments']], ['宣告', 'A', 'A', 'B'])
        self.assertEqual(self.archive.search(text='手錶')['rows'][0]['transcript'], '宣告：歡迎來電\nA：您好，維修中心\nB：我想問手錶')
        self.assertEqual(self.t.progress()['outdated'], 2)
        # A failed redo keeps the older transcript and waits a week.
        other = self.t.claim('mac', 1, engine='v2')[0]
        self.t.fail(other['day'], other['key'], other['version'], 'diarizer crashed')
        self.assertEqual(self.t.get(other['day'], other['key'])['status'], 'done')
        self.assertEqual([i['key'] for i in self.t.claim('mac', 5, engine='v2')], [k for k in ('0', '1', '2') if k not in (redo['key'], other['key'])])
        with self.assertRaises(ValueError): clean_segments([dict(start=0, text='a', speaker='x' * 13)])

    def test_search_and_export_use_transcript_text(self):
        item = self.t.claim('mac', 1)[0]; self.t.submit(item['day'], item['key'], item['version'], SEGMENTS)
        found = self.archive.search(text='停產')
        self.assertEqual([r['key'] for r in found['rows']], [item['key']])
        self.assertIn('退款', found['rows'][0]['transcript'])
        self.assertEqual(self.archive.search(text='100%')['total'], 0)  # LIKE wildcards are literal
        rows = self.archive.export()
        sheet = zipfile.ZipFile(io.BytesIO(recording_query.xlsx(recording_query.EXPORT_HEADER, [recording_query.export_row(r) for r in rows]))).read('xl/worksheets/sheet1.xml').decode()
        self.assertIn('逐字稿', sheet); self.assertIn('您好，這裡是維修中心 平板已經停產，可以退款', sheet)
        self.assertEqual(self.archive.statistics(period='year', text='維修')['totals']['total'], 1)

    def test_segment_validation_and_snippet(self):
        for bad in ('x', [dict(start=-1, end=1, text='a')], [dict(start=5, end=1, text='a')], [dict(start=True, end=1, text='a')], [dict(start=0, text=1)]):
            with self.assertRaises(ValueError): clean_segments(bad)
        self.assertEqual(clean_segments([dict(start=2, end=3, text='b\x00'), dict(start=1, text='a')])[0]['text'], 'a')
        self.assertEqual(clean_segments([dict(start=0, text='您好 ，這裡 。')])[0]['text'], '您好，這裡。')
        self.assertEqual(snippet('一二三四五六七八九十', '五', width=2), '…三四五六七…')

class HelperHTTPTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(); root = Path(cls.temp.name); cfg = root / 'config.json'
        cfg.write_text(json.dumps(dict(username='test', password='test', device_mac='02:00:00:00:00:01')))
        backed_up(root / 'data')
        old = {k: os.environ.get(k) for k in ['DMECOM_CONFIG', 'DMECOM_DATA']}
        os.environ.update(DMECOM_CONFIG=str(cfg), DMECOM_DATA=str(root / 'data'))
        try:
            spec = importlib.util.spec_from_file_location('transcript_test_server', Path(__file__).with_name('server.py'))
            cls.module = importlib.util.module_from_spec(spec); spec.loader.exec_module(cls.module)
        finally:
            for k, v in old.items():
                if v is None: os.environ.pop(k, None)
                else: os.environ[k] = v
        cls.http = ThreadingHTTPServer(('127.0.0.1', 0), cls.module.Handler)
        cls.thread = threading.Thread(target=cls.http.serve_forever, daemon=True); cls.thread.start()
        cls.url = 'http://127.0.0.1:' + str(cls.http.server_port)
        cls.token = cls.module.TRANSCRIPTS.token()

    @classmethod
    def tearDownClass(cls): cls.http.shutdown(); cls.http.server_close(); cls.thread.join(3); cls.temp.cleanup()

    def api(self, path, data, token=None):
        req = urllib.request.Request(self.url + path, json.dumps(data).encode(), {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + (token or self.token)})
        with urllib.request.urlopen(req) as r: return json.loads(r.read())

    def get(self, path):
        with urllib.request.urlopen(self.url + path) as r: return r.read().decode()

    def test_helper_round_trip_and_pages(self):
        with self.assertRaises(urllib.error.HTTPError) as e: self.api('/api/transcriber/claim', {}, token='wrong')
        self.assertEqual(e.exception.code, 401)
        item = self.api('/api/transcriber/claim', dict(worker='Air', limit=1))['items'][0]
        result = self.api('/api/transcriber/result', dict(item, worker='Air', engine='apple-speech', segments=SEGMENTS))
        self.assertEqual(result['segments'], 2)
        q = urllib.parse.urlencode(dict(date=item['day'], key=item['key']))
        self.assertEqual(json.loads(self.get('/api/transcript?' + q))['segments'][1]['text'], '平板已經停產，可以退款')
        page = self.get('/?start=&end=&text=' + urllib.parse.quote('停產'))
        self.assertIn('<mark>停產</mark>', page); self.assertIn('通話內容', page)
        progress = self.get('/transcripts')
        self.assertIn('已轉完', progress); self.assertIn('運作中', progress); self.assertIn(self.token, progress)
        with self.assertRaises(urllib.error.HTTPError) as e: self.api('/api/transcriber/result', dict(item, segments='bad'))
        self.assertEqual(e.exception.code, 400)

    def test_request_needs_page_nonce(self):
        other = self.module.ARCHIVE.search(start='', end='', call_type='RECORDED', sort='time')['rows'][0]
        body = urllib.parse.urlencode(dict(date=other['day'], key=other['key'], csrf='wrong')).encode()
        req = urllib.request.Request(self.url + '/transcripts/request', body, {'Origin': self.url})
        with self.assertRaises(urllib.error.HTTPError): urllib.request.urlopen(req)
        body = urllib.parse.urlencode(dict(date=other['day'], key=other['key'], csrf=self.module.CSRF)).encode()
        with urllib.request.urlopen(urllib.request.Request(self.url + '/transcripts/request', body, {'Origin': self.url})) as r:
            self.assertIn(json.loads(r.read())['status'], ('queued', 'done', 'working'))

if __name__ == '__main__': unittest.main()
