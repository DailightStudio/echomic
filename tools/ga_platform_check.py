"""GA4 platform x appVersion x date check: is iOS data reaching Google Analytics?

Read-only (Data API runReport). Usage:
  python tools/ga_platform_check.py --since 2026-12-01 --min-version 1.0.6

Exit 0 if at least one iOS row has appVersion >= --min-version and date >= --since,
exit 1 otherwise (or on API error). Credentials: GA_CREDENTIALS env var, else the
shared deploy service account used by .agent_handoff/ga_ref_breakdowns.py.
"""
import argparse
import datetime
import os
import re
import sys

from google.auth.transport.requests import AuthorizedSession
from google.oauth2 import service_account

CRED = os.environ.get(
    'GA_CREDENTIALS',
    r'C:\Users\Jay-server\Desktop\projects\eolmalka\credentials\pindog-eas-deploy.json')
URL = 'https://analyticsdata.googleapis.com/v1beta/properties/560635676:runReport'
EVENTS = ['first_open', 'session_start', 'echo_start']


def vkey(v):
    """'1.0.7' -> (1, 0, 7); non-numeric parts are ignored, so '1.0.7-beta' == 1.0.7."""
    return tuple(int(p) for p in re.findall(r'\d+', v))


def run_report(sess, since, dims, mets, flt=None):
    body = {
        'dateRanges': [{'startDate': since, 'endDate': 'today'}],
        'dimensions': [{'name': d} for d in dims],
        'metrics': [{'name': m} for m in mets],
        'limit': 10000,
    }
    if flt:
        body['dimensionFilter'] = flt
    r = sess.post(URL, json=body).json()
    if 'error' in r:
        raise RuntimeError(r['error'].get('message', str(r['error'])))
    return [([d['value'] for d in row['dimensionValues']],
             [int(m['value']) for m in row['metricValues']])
            for row in r.get('rows', [])]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--since', required=True, help='YYYY-MM-DD')
    ap.add_argument('--min-version', required=True, help='e.g. 1.0.7')
    a = ap.parse_args()
    try:
        datetime.date.fromisoformat(a.since)
        minv = vkey(a.min_version)
        if not minv:
            raise ValueError('bad --min-version')
    except ValueError as e:
        ap.error(str(e))

    c = service_account.Credentials.from_service_account_file(
        CRED, scopes=['https://www.googleapis.com/auth/analytics.readonly'])
    sess = AuthorizedSession(c)
    try:
        rows = run_report(
            sess, a.since, ['platform', 'appVersion', 'date', 'eventName'],
            ['activeUsers', 'eventCount'],
            {'filter': {'fieldName': 'eventName', 'inListFilter': {'values': EVENTS}}})
        totals = run_report(sess, a.since, ['platform'], ['activeUsers'])
    except Exception as e:  # network / auth / API error: fail closed
        print('GA error:', e, file=sys.stderr)
        return 1

    print('== platform | appVersion | date | event : activeUsers eventCount (since %s)' % a.since)
    ok = False
    for (plat, ver, date, ev), (users, cnt) in sorted(rows):
        print(' | '.join((plat, ver, date, ev)), ':', users, cnt)
        if plat.lower() == 'ios' and vkey(ver) >= minv and date >= a.since.replace('-', ''):
            ok = True
    print('== activeUsers by platform (same window)')
    for (plat,), (users,) in sorted(totals):
        print(plat, ':', users)
    print('RESULT:', 'OK' if ok else 'FAIL',
          '- iOS row with appVersion >= %s since %s %s' % (a.min_version, a.since, 'found' if ok else 'not found'))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
