# 本地测试页：贴吧真实网页脚本 + 假接口。不联网发帖。
import http.server, json, sys, urllib.parse, time, re
B='//tb3.bdstatic.com/tb/pc/'
C=['runtime.0ebd5bb6','polyfill.5a74f025','vendor.ff5bfa5a','base.4b3c29af','tb-vui.c3dc7072','tb-vui-style-theme-default.5834a4e6']
M=['core-vendors.c4066c5c','core-common.32cdf0d7','index.9814f2e3']
css=['core-vendors.7ea01c49','core-common.b21bd196','index.b82d8962']
HTML='<!DOCTYPE html><html><head><meta charset="utf-8"><title>harness</title>'+''.join(f'<link rel="stylesheet" href="https:{B}pc-main-core/static/css/{c}.css">' for c in css)+'</head><body><div id="app"></div>'+''.join(f'<script src="https:{B}pc-common/static/js/{c}.js"></script>' for c in C)+''.join(f'<script src="https:{B}pc-main-core/static/js/{c}.js"></script>' for c in M)+'</body></html>'
MODE={'login':'1','post':'ok','upload':'ok','block':'0'}
LOG=open('log.txt','a',encoding='utf8',buffering=1)
FORUM={'id':35,'name':'测试','fname':'测试','avatar':'','member_num':100,'thread_num':5,'post_num':9,'is_like':1,'user_level':3,'sign_in_info':{'user_info':{'is_sign_in':0}},'post_prefix':{},'cur_score':1,'levelup_score':5}
TABS=[{'tab_id':0,'tab_type':1,'tab_name':'热门','is_general_tab':0},{'tab_id':101,'tab_type':3,'tab_name':'闲聊','is_general_tab':1},{'tab_id':102,'tab_type':3,'tab_name':'求助','is_general_tab':1}]
posts=[0]
def api(path,q,body):
    pop={'can_post':'0' if MODE['block']=='1' else '1','block_info':'您已被本吧封禁' if MODE['block']=='1' else ''}
    if 'thread/add_pc' in path:
        posts[0]+=1
        LOG.write('ADD '+json.dumps(form(body),ensure_ascii=False)+'\n')
        m=MODE['post']
        if m=='slow': time.sleep(3)
        if m=='reject': return {'no':230,'errno':230,'error_code':'230','error_msg':'标题含有违规内容','errmsg':'标题含有违规内容','data':{'error_code':'230','error_msg':'标题含有违规内容'}}
        if m=='vcode' and 'svcp_stk' not in str(body): return {'no':40,'errno':40,'error_code':'40','error_msg':'需要验证码','data':{'error_code':'40','info':{'need_vcode':'1','vcode_md5':'x'}}}
        return {'no':0,'errno':0,'error_code':'0','error_msg':'','msg':'发布成功','tid':'11999888777','pid':'155000111222','exp_info':{}}
    if 'uploadPicture' in path:
        if MODE['upload']=='bad': return {'no':1,'error_code':'1','error_msg':'图片上传失败','data':{}}
        MODE['n']=MODE.get('n',0)+1; n=MODE['n']
        return {'no':0,'error_code':'0','picId':str(70000+n),'picInfo':{'originPic':{'picUrl':'https://tb3.bdstatic.com/emoji/x.png','width':60,'height':40}}}
    if 'publishConf' in path: return {'no':0,'error_code':'0','config':{'content_statement':{'statements':['内容由AI生成','虚构演绎']}}}
    user={'user_id':99,'name':'harness','name_show':'测试号','portrait':'x','is_login':1} if MODE['login']=='1' else {}
    r={'no':0,'errno':0,'error_code':'0','error_msg':'success','user':user,'forum':FORUM,'anti':{'tbs':'t','block_pop_info':pop},'msg':{},'frs_main_tab_list':TABS,'nav_tab_info':{'tab':TABS},'frs_tab_info':TABS,'tab_info':TABS,'thread_list':[],'user_list':[],'page':{'has_more':0,'current_page':1},'page_data':{'feed_list':[]},'data':{'user':user,'is_login':int(MODE['login']),'forum':FORUM,'anti':{'tbs':'t','block_pop_info':pop}},'is_login':int(MODE['login'])}
    r['data'].update({k:v for k,v in r.items() if k!='data'}); return r
def form(b):
    t=b.decode('utf8','replace')
    r=dict(re.findall(r'name="([^"]+)"\r\n(?:Content-[^\r]*\r\n)*\r\n(.*?)\r\n--',t,re.S))
    return r or dict(urllib.parse.parse_qsl(t))
class H(http.server.BaseHTTPRequestHandler):
    def out(s,b,t):
        s.send_response(200); s.send_header('Content-Type',t); s.send_header('Content-Length',str(len(b))); s.send_header('Cache-Control','no-store'); s.end_headers(); s.wfile.write(b)
    def go(s):
        u=urllib.parse.urlparse(s.path); q=dict(urllib.parse.parse_qsl(u.query))
        body=s.rfile.read(int(s.headers.get('Content-Length') or 0))
        if u.path=='/mode': MODE.update({'hang':'0','hung':0}); MODE.update(q); posts[:]=[0]; return s.out(json.dumps(MODE).encode(),'application/json')
        if u.path=='/scripts.json': return s.out(open('scripts.json','rb').read(),'application/json')
        if u.path=='/count': return s.out(str(posts[0]).encode(),'text/plain')
        if u.path=='/hang.js':
            MODE['hung']=MODE.get('hung',0)+1
            if MODE['hung']<=int(MODE.get('hang','0')): time.sleep(120)
            return s.out(b'','text/javascript')
        if u.path in('/','/f') or u.path.startswith('/p/'): return s.out((HTML.replace('<div id="app">','<script src="/hang.js"></script><div id="app">') if MODE.get('hang','0')!='0' else HTML).encode(),'text/html; charset=utf-8')
        LOG.write(f'{s.command} {s.path[:160]} {len(body)}\n')
        s.out(json.dumps(api(u.path,q,body),ensure_ascii=False).encode(),'application/json')
    do_GET=do_POST=do_OPTIONS=go
    def log_message(s,*a): pass
http.server.ThreadingHTTPServer(('127.0.0.1',int(sys.argv[1]) if len(sys.argv)>1 else 8799),H).serve_forever()
