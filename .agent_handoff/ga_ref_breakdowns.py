from google.oauth2 import service_account
from google.auth.transport.requests import AuthorizedSession
c=service_account.Credentials.from_service_account_file(r'C:\Users\Jay-server\Desktop\projects\eolmalka\credentials\pindog-eas-deploy.json',scopes=['https://www.googleapis.com/auth/analytics.readonly'])
s=AuthorizedSession(c)
U='https://analyticsdata.googleapis.com/v1beta/properties/560635676:runReport'
def rep(dims,mets=('activeUsers','eventCount'),flt=None,dr='90daysAgo',lim=60):
    b={"dateRanges":[{"startDate":dr,"endDate":"today"}],"dimensions":[{"name":d} for d in dims],"metrics":[{"name":m} for m in mets],"limit":lim}
    if flt: b["dimensionFilter"]=flt
    r=s.post(U,json=b).json()
    if 'error' in r: print(r['error']['message']);return
    for row in r.get('rows',[]): print(' | '.join(v['value'] for v in row['dimensionValues']),' : ',' '.join(v['value'] for v in row['metricValues']))
def ev(names): return {"filter":{"fieldName":"eventName","inListFilter":{"values":names}}}
F=['first_open','echo_start','echo_stop','preset_select','record_start','record_stop','autotune_hold','start_failed','app_remove']
print('== by platform'); rep(['platform','eventName'],flt=ev(F))
print('== by version'); rep(['appVersion','eventName'],flt=ev(F),lim=100)
print('== echo_stop reason'); rep(['customEvent:reason'],flt=ev(['echo_stop']))
print('== start_failed cause'); rep(['customEvent:cause'],flt=ev(['start_failed']))
print('== echo_start output/mode'); rep(['customEvent:output','customEvent:mode'],flt=ev(['echo_start']))
print('== first_open by week'); rep(['isoYearIsoWeek','eventName'],flt=ev(['first_open','echo_start','app_remove']),lim=100)
print('== country'); rep(['country'],mets=('activeUsers',),lim=10)
