import json, urllib.request
B='http://127.0.0.1:18499/api/'
def call(m, u, d=None, t=None):
    r=urllib.request.Request(B+u, json.dumps(d).encode() if d is not None else None, {'Content-Type':'application/json', **({'Authorization':t} if t else {})}, method=m)
    return json.load(urllib.request.urlopen(r))
t=call('POST','collections/_superusers/auth-with-password',{'identity':'bench@example.com','password':'benchbench12'})['token']
call('POST','collections',{'name':'posts','type':'base','listRule':'','viewRule':'','fields':[{'name':'title','type':'text'},{'name':'author','type':'text'},{'name':'body','type':'text'},{'name':'views','type':'number'},{'name':'public','type':'bool'},{'name':'created','type':'autodate','onCreate':True},{'name':'tags','type':'json'}]},t)
for i in range(1000): call('POST','collections/posts/records',{'title':f'Post number {i}','author':f'author{i%17}','body':'Lorem ipsum dolor sit amet, '*8,'views':i*3,'public':i%2==0,'tags':['a',str(i%5)]},t)
