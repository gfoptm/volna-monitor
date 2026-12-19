"""Find additional public HLS feeds, retaining only verified, version-specific backups."""
import base64
import collections
import concurrent.futures as futures
import hashlib
import ipaddress
import json
import re
import socket
import time
import urllib.parse as url
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
GUIDE = ROOT/'Guide' if (ROOT/'Guide').exists() else ROOT.parent/'shared/Guide'
PROVIDERS = tuple(json.loads((GUIDE/'discovery.json').read_text())['providers'])
MOVIES = {'movies','series','comedy','classic'}
LIMIT = 64
MAX_EXTRA = 3
# These generic IDs have also been used for unrelated stations or local editions.
AMBIGUOUS = {'BST.ru|SD','NTVHit.ru|SD','RBKTV.ru|SD','NTV.ru|SD','Clan.es|SD'}
ARCHIVES = ['c7ea70278dd9374a6782ee0df6aad2a615f903cb','ab0f227fba698fcb6a4fc87c54fd2c5b2ca2bbf2','8e285cffbfb1b235965189163e3af352ea58c0b3']
FILES = ['ru','ru_ntv','ru_smotrim','ru_bonustv','ru_rt','us','us_amagi','us_roku',
         'us_klowdtv','us_samsung','us_tvs','us_wurl','us_xumo','us_frequency','us_tcl',
         'ca','gb','au','de','fr','in','es','it','kz','by','ua','cn','br','mx','jp']


def digest(value):
    return base64.b64encode(hashlib.sha256(value.encode()).digest()).decode()


def split(raw):
    try:
        p = url.urlsplit(raw)
        if (p.scheme == 'https' and p.hostname and p.username is None and p.port is None
                and re.fullmatch(r'[a-z0-9.-]+',p.hostname) and not p.fragment and '\\' not in raw):
            return p
    except (ValueError, TypeError):
        pass


def markets(raw):
    # Distribution platforms may label two markets with the same tvg-id.
    pattern = r'(?:^|[./_-])(?:samsung|rakuten|vizio|lg|roku|tcl|xumo)?(us|ca|uk|gb|au|nz|de|fr|es|it|br|mx|in|ru|kz|by)(?=[./_-])'
    return {v if v!='gb' else 'uk' for v in re.findall(pattern,raw.lower())}


def correct_edition(raw, channel):
    version = channel['id'].partition('|')[2].lower()
    expected = {'uk' if version=='gb' else version} if version in (
        'us','ca','uk','gb','au','nz','de','fr','es','it','br','mx','in','ru','kz','by') else set()
    if not expected:
        expected = {v for u in channel['urls'] for v in markets(u)}
    hints = markets(raw)
    return not expected or not hints or bool(expected & hints)


def eligible(raw, channel):
    p = split(raw)
    if not p or not re.fullmatch(r'https://[a-z0-9.-]+/[a-zA-Z0-9._~+/:@-]+\.m3u8', raw) or len(raw)>512:
        return False
    if '..' in raw or '/manifest/' in raw or 'takedownslate' in raw.lower():
        return False
    if channel['id'] in AMBIGUOUS or not correct_edition(raw,channel):
        return False
    if channel['id'].startswith(('Russia1.ru|','Russia24.ru|')):
        version = channel['id'].split('|')[1]
        region = version[7:] if version.startswith('Region-') else '0'
        if not p.path.startswith('/vgtrk/'+region+'/'+channel['id'].split('.')[0].lower()+'-'):
            return False
    return any(p.hostname == suffix or p.hostname.endswith('.'+suffix) for suffix in PROVIDERS) or any(
        url.urlsplit(s).hostname == p.hostname for s in channel['urls'])


def public(raw):
    p = split(raw)
    if not p or not all(ipaddress.ip_address(a[4][0]).is_global for a in socket.getaddrinfo(p.hostname,443)):
        raise ValueError('unsafe origin')


class SecureRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        public(newurl)
        return super().redirect_request(req,fp,code,msg,headers,newurl)


def get(raw, limit, media=False):
    public(raw)
    headers = {'User-Agent':'Volna/1.0', 'Accept-Encoding':'identity'}
    if media:
        headers['Range']='bytes=0-%d'%(limit-1)
    with urllib.request.build_opener(SecureRedirect()).open(
            urllib.request.Request(raw,headers=headers),timeout=5) as response:
        if response.status not in (200,206):
            raise ValueError('no data')
        return response.read(limit),response.url


def fetch(raw):
    try:
        return get(raw, 25000000)[0].decode('utf-8-sig')
    except Exception:
        return ''


def index_rows(channels, slot):
    # Re-read the live indexes, plus a rotating selection of older published lists.
    urls=['https://iptv-org.github.io/api/streams.json',
          'https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8']
    ref=ARCHIVES[slot%len(ARCHIVES)]
    files=FILES[:8]+[FILES[8+(slot*5+i)%(len(FILES)-8)] for i in range(5)]
    # Include new playlist edits before the next consolidated API export.
    urls += ['https://raw.githubusercontent.com/iptv-org/iptv/master/streams/'+name+'.m3u' for name in files[:8]]
    urls += ['https://raw.githubusercontent.com/iptv-org/iptv/'+ref+'/streams/'+name+'.m3u' for name in files]
    with futures.ThreadPoolExecutor(6) as pool:
        payloads=list(pool.map(fetch,urls))
    try:
        streams=json.loads(payloads[0])
    except ValueError:
        return [],0
    if not isinstance(streams,list) or len(streams)<100:
        return [],0
    entries=[]
    blocked=set()
    for s in streams:
        raw=s.get('url','')
        if s.get('user_agent') or s.get('referrer') or 'Geo-blocked' in (s.get('labels') or []):
            blocked.add(raw.split('?')[0])
            continue
        entries.append(((s.get('channel') or '')+'|'+(s.get('feed') or ''),raw))
    station=collections.defaultdict(list)
    for key in channels:
        station[key.partition('|')[0]].append(key)
    for playlist in payloads[1:]:
        key=None
        for line in playlist.splitlines():
            line=line.strip()
            if line.startswith('#EXTINF:'):
                key=None
                m=re.search(r'tvg-id="([^"]+)"',line)
                if m and not re.search(r'geo.block|user.agent|referrer|\[geo',line,re.I):
                    token=m[1].replace('@','|')
                    if '|' in token:
                        key=token
                    elif len(station[token])==1 and station[token][0].partition('|')[2] in ('HD','SD',''):
                        key=station[token][0]
            elif key:
                if line.startswith('https://'):
                    entries.append((key,line))
                key=None
    return [(k,u) for k,u in entries if u.split('?')[0] not in blocked], sum(bool(t) for t in payloads)


def working(report, row, now):
    # A failed sample retains its previous bitrate. blockedUntil is nonzero until success.
    speeds=report.get('speeds',{})
    def good(h):
        q=speeds.get(h,{})
        return q.get('kbps',0)>0 and q.get('blockedUntil',0)==0 and 0<=now-q.get('checked',0)<=7200
    result=[h for h in row['urls'] if good(h)]
    rec=report['health']['records'].get(row['id'],{})
    if rec.get('index')==-1 and rec.get('failures')==0 and 0<=now-rec.get('checked',0)<=7200:
        result.append('provider')
    return result


def candidates(channels, report, entries, now, slot):
    targets={}
    known=set()
    for c in report['channels']:
        known.update(c['urls'])
        if len(working(report,c,now))==1 and len(report.get('discovered',{}).get(c['id'],[]))<MAX_EXTRA:
            targets[c['id']]=c
    result=set()
    existing={u.split('?')[0] for c in channels.values() for u in c['urls']}
    for key,raw in entries:
        if not isinstance(raw,str):continue
        if key.startswith(('Russia1.ru|','Russia24.ru|')) and key.endswith(('|SD','|HD')):
            m=re.search('/vgtrk/([^/]+)/',raw)
            if m and not m[1].isdigit():
                key=key.partition('|')[0]+'|Region-'+m[1]
        if key=='TNT.ru|SD':key='TNT.ru|Live'
        if key not in targets or raw in existing or digest(raw) in known:continue
        if eligible(raw,channels[key]):result.add((key,raw))
    def priority(pair):
        key,raw=pair
        c=channels[key]
        return (0 if c['country']=='RU' or c['genre'] in MOVIES else 1, digest(str(slot)+key+raw))
    ordered=sorted(result,key=priority)
    if len(ordered)>LIMIT:
        # Reserve capacity for all genres, and rotate candidates each scan.
        other=[p for p in ordered if priority(p)[0]]
        main=[p for p in ordered if not priority(p)[0]]
        ordered=main[:max(LIMIT-16,LIMIT-len(other))]+other[:max(16,LIMIT-len(main))]
    return len(targets),ordered[:LIMIT]


def probe(raw):
    try:
        start=time.monotonic()
        for depth in range(3):
            data,base=get(raw,131072)
            lines=[s.strip() for s in data.decode('utf-8-sig').splitlines() if s.strip()]
            if not lines or lines[0]!='#EXTM3U' or '#EXT-X-ENDLIST' in lines or b'takedownslate' in data.lower():
                return None
            if any(s.startswith('#EXT-X-KEY') and 'METHOD=NONE' not in s for s in lines):return None
            variants=[lines[i+1] for i,s in enumerate(lines[:-1]) if s.startswith('#EXT-X-STREAM-INF:')]
            if not variants:break
            raw=url.urljoin(base,variants[0])
        if not any(s.startswith('#EXTINF:') for s in lines):return None
        parts=[s for s in lines if not s.startswith('#')]
        part=url.urljoin(base,parts[-min(len(parts),2)])
        begin=time.monotonic()
        sample,final=get(part,65536,True)
        elapsed=max(time.monotonic()-begin,0.001)
        if len(sample)<1024 or sample.lstrip().startswith((b'<',b'{',b'#EXTM3U')):return None
        if not (sample[:1]==b'G' and sample[188:189]==b'G' or
                any(x in sample[:128] for x in (b'styp',b'moof',b'ftyp',b'sidx',b'ID3'))):return None
        seq=next((int(s.partition(':')[2]) for s in lines if s.startswith('#EXT-X-MEDIA-SEQUENCE:')),0)
        return (seq,url.urlsplit(part).path,hashlib.sha256(sample).hexdigest(),base.split('?')[0],
                max(1,int(len(sample)*.008/elapsed)),int(1000*(time.monotonic()-start)))
    except Exception:
        return None


def advancing(a,b):
    return bool(a and b and a[2]!=b[2] and (b[0]>a[0] or a[1]!=b[1]))


def prune_editions(state, channels):
    rows = {c['id']: c for c in state['channels']}
    extras = state.get('discovered', {})
    for key in list(extras):
        for raw in list(extras[key]):
            if key in channels and eligible(raw, channels[key]):
                continue
            extras[key].remove(raw)
            h = digest(raw)
            if key not in rows or h not in rows[key]['urls']:
                continue
            row = rows[key]
            i = row['urls'].index(h)
            row['urls'].pop(i)
            state.get('reserveFailures',{}).pop(h,None)
            rec = state['health']['records'].get(key)
            if rec and rec['index'] > i:
                rec['index'] -= 1
            elif rec and rec['index'] == i:
                active = working(state,row,time.time())
                rec['index'] = row['urls'].index(active[0]) if active else -2
                if not active:
                    rec.update(failures=2,due=0)
        if not extras[key]:
            del extras[key]


def main():
    file=Path('monitor-v1.json')
    state=json.loads(file.read_text())
    channels={c['id']:c for c in json.loads(Path('base.json').read_text())}
    prune_editions(state,channels)
    slot=int(time.time()//1800)
    entries,lists=index_rows(channels,slot)
    now=int(time.time())
    total,queue=candidates(channels,state,entries,now,slot)
    print(f'{total} single-source feeds, {lists} indexes, {len(queue)} candidates',flush=True)
    by_id={c['id']:c for c in state['channels']}
    extras=state.setdefault('discovered',{})
    added=0
    with futures.ThreadPoolExecutor(8) as pool:
        first=list(pool.map(probe,[u for k,u in queue]))
        pending=[(k,u,a) for (k,u),a in zip(queue,first) if a]
        if pending:time.sleep(16)
        second=list(pool.map(probe,[u for k,u,a in pending]))
        for (key,raw,a),b in zip(pending,second):
            if not advancing(a,b) or len(extras.get(key,[]))>=MAX_EXTRA:continue
            if sum(b[2]==s[2] for s in second if s)>1:continue
            alive=working(state,by_id[key],int(time.time()))
            if not alive:continue
            # Reject a second listing of the same media playlist.
            same=[u for u in channels[key]['urls'] if digest(u) in alive]
            if same:
                original=probe(same[0])
                if not original or original[3]==b[3]:continue
            keyhash=digest(raw)
            if keyhash in state['speeds']:continue
            extras.setdefault(key,[]).append(raw)
            by_id[key]['urls'].append(keyhash)
            state['speeds'][keyhash]=dict(kbps=min(a[4],b[4]),latencyMs=max(a[5],b[5]),
                reliability=.88,checked=time.time(),blockedUntil=0)
            added+=1
    state['search']=dict(single=total,indexes=lists,tested=len(queue),added=added,retained=sum(map(len,extras.values())))
    state['saved']=time.time()
    print(state['search'],flush=True)
    temp=file.with_suffix('.tmp')
    temp.write_text(json.dumps(state,ensure_ascii=False,separators=(',',':')))
    temp.replace(file)


if __name__=='__main__':main()
