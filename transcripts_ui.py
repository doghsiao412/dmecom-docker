"""Transcript progress, helper status and helper setup page."""
import datetime as dt
import html
import shlex
import urllib.parse

REPO='https://github.com/doghsiao412/dmecom-docker'

def esc(value):return html.escape(str(value if value is not None else ''),quote=True)

def helper_state(seen,moment=None):
    if not seen:return '尚未連線','小幫手還沒有連線過。照下方步驟在 Mac 上安裝後，這裡會顯示最後連線時間。'
    moment=moment or dt.datetime.now()
    try:age=(moment-dt.datetime.fromisoformat(seen['at'])).total_seconds()
    except (KeyError,ValueError):return '未知',''
    when=seen['at'].replace('T',' ')
    if age<=180:return '運作中',esc(seen.get('worker'))+' · 最後連線 '+esc(when)
    return '離線',esc(seen.get('worker'))+' · 最後連線 '+esc(when)+'。Mac 睡眠、關機或網路中斷時會暫停，恢復後自動接續。'

def render_transcripts(progress,token,base_url,csrf,message=''):
    state,detail=helper_state(progress['seen'])
    body='<p class="ok">'+esc(message)+'</p>' if message else ''
    body+='<section><div class="section-heading"><div><h2>轉換進度</h2><p>小幫手：<strong>'+esc(state)+'</strong>　'+detail+'</p></div></div>'
    done,ready=progress['done'],progress['ready']
    percent=('%.1f%%'%(done*100/ready)) if ready else '—'
    body+='<div class="transcript-progress">'+''.join('<div><span>'+label+'</span><strong>'+esc(value)+'</strong></div>' for label,value in [
        ('已轉完',str(done)+' 通'),('完成比例',percent),('尚未轉換',str(progress['remaining'])+' 通'),('優先排隊',str(progress['queued'])+' 通'),('轉換失敗',str(progress['failed'])+' 通')]+([('待加上說話者',str(progress['outdated'])+' 通')] if progress.get('outdated') else []))+'</div>'
    body+='<p class="muted">新的電話會先轉，舊錄音從最近的往回補。播放錄音時可以看逐字稿，也可以按「優先轉這通」插隊。錄音清單的「通話內容」欄位可以搜尋已轉好的逐字稿。</p><p class="muted">逐字稿裡的「說話者 A／B」是依聲音特徵推測的，電話音質下常會分錯，只能當參考。較早轉好、還沒有分說話者的逐字稿，會在新電話都轉完後重新處理，處理期間仍可正常查看。</p></section>'
    if progress['failed_items']:
        body+='<section><h2>轉換失敗</h2><div class="scroll"><table><tr><th>通話時間</th><th>電話</th><th>原因</th><th></th></tr>'
        for f in progress['failed_items']:
            body+='<tr><td>'+esc((f['timestamp'] or '').replace('T',' '))+'</td><td>'+esc(f['phone'])+'</td><td>'+esc(f['error'])+'</td><td><form method="post" action="/transcripts/retry"><input type="hidden" name="csrf" value="'+esc(csrf)+'"><input type="hidden" name="date" value="'+esc(f['day'])+'"><input type="hidden" name="key" value="'+esc(f['key'])+'"><button>重新轉換</button></form></td></tr>'
        body+='</table></div></section>'
    command='cd ~/Downloads && curl -fsSL '+REPO+'/archive/refs/heads/main.tar.gz | tar xz && cd dmecom-docker-main/mac-transcriber && ./install.sh '+shlex.quote(base_url)+' '+shlex.quote(token)
    body+='<section id="helper-setup"><h2>在 Mac 上安裝小幫手</h2><p>需要 Apple 晶片的 Mac、macOS 26 以上。語音辨識完全在 Mac 本機進行，錄音和逐字稿只在 Mac 與 NAS 之間傳送。</p>'
    body+='<ol><li>在那台 Mac 打開「終端機」，貼上下方指令執行。指令會從 GitHub 下載小幫手並安裝；第一次會下載中文語音模型和說話者模型。</li><li>已經裝過的 Mac 再執行一次同一行指令，就會更新到最新版。</li><li>回到這頁，小幫手狀態變成「運作中」就完成了。</li></ol>'
    body+='<details><summary>顯示安裝指令（含連線金鑰）</summary><code class="install-command">'+esc(command)+'</code><p class="muted">金鑰只用來讓小幫手交回逐字稿，請勿公開。</p></details>'
    body+='<details><summary>Mac 要保持運作的設定</summary><ul><li>接上電源，螢幕蓋子保持打開。</li><li>「系統設定 → 電池 → 選項」打開「接上電源時，螢幕關閉後避免自動睡眠」。</li><li>「系統設定 → 使用者與群組」設定開機自動登入，停電重開後小幫手才會自己恢復。</li></ul></details></section>'
    return body
