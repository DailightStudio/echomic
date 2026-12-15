exec(open('.agent_handoff/ga_ref_breakdowns.py',encoding='utf-8').read().split("F=[")[0])
# cohort retention: weekly cohorts by first touch
b={"dimensions":[{"name":"cohort"},{"name":"cohortNthDay"}],"metrics":[{"name":"cohortActiveUsers"}],
 "cohortSpec":{"cohorts":[{"name":f"w{i}","dimension":"firstSessionDate","dateRange":{"startDate":sd,"endDate":ed}} for i,(sd,ed) in enumerate([("2026-10-26","2026-11-08"),("2026-11-09","2026-11-22"),("2026-11-23","2026-12-06")])],
 "cohortsRange":{"granularity":"DAILY","startOffset":0,"endOffset":14}}}
r=s.post(U,json=b).json()
if 'error' in r: print(r['error'])
from collections import defaultdict
d=defaultdict(dict)
for row in r.get('rows',[]): d[row['dimensionValues'][0]['value']][int(row['dimensionValues'][1]['value'])]=int(row['metricValues'][0]['value'])
for k in sorted(d): print(k,[d[k].get(i,0) for i in range(15)])
print('== sessions per user dist (sessions bucket)')
rep(['newVsReturning'],mets=('activeUsers','sessions','userEngagementDuration'))
print('== custom metric probe')
rep(['eventName'],mets=('eventCount','averageSessionDuration'),flt=ev(['echo_stop']))
