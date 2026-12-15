"""Print EchoMic GA4 reports using a read-only service account.

Install google-auth and requests, then set GA_SA_KEY to the key file path.
"""

import argparse
from datetime import date, timedelta
import os
import sys

PROPERTY = '560635676'
URL = f'https://analyticsdata.googleapis.com/v1beta/properties/{PROPERTY}:runReport'
SCOPE = 'https://www.googleapis.com/auth/analytics.readonly'
FUNNEL = (
    'first_open', 'echo_start', 'preset_select', 'record_start', 'record_stop',
    'recording_play', 'recording_share', 'autotune_hold', 'ad_interstitial_shown',
    'review_prompt_shown', 'reminder_scheduled', 'reminder_open', 'app_remove',
)


def run_report(session, body):
    try:
        response = session.post(URL, json=body, timeout=30)
        data = response.json()
        if 'error' in data:
            print(f"GA API error: {data['error']['message']}", file=sys.stderr)
            return []
        response.raise_for_status()
    except (OSError, ValueError) as exc:
        print(f'GA request failed: {exc}', file=sys.stderr)
        return []
    return [
        tuple(v['value'] for v in row['dimensionValues'] + row['metricValues'])
        for row in data.get('rows', [])
    ]


def rep(session, days, dims, mets=('activeUsers', 'eventCount'), flt=None):
    body = {
        'dateRanges': [{'startDate': f'{days - 1}daysAgo', 'endDate': 'today'}],
        'dimensions': [{'name': dimension} for dimension in dims],
        'metrics': [{'name': metric} for metric in mets],
    }
    if flt is not None:
        body['dimensionFilter'] = flt
    return run_report(session, body)


def ev(names):
    return {'filter': {'fieldName': 'eventName', 'inListFilter': {'values': names}}}


def percent(users, base):
    return f'{users / base:.1%}' if base else '—'


def print_retention(session):
    print('\n2. Cohort retention')
    newest_end = date.today() - timedelta(days=8)
    cohorts = []
    for weeks_back in (4, 2, 0):
        end = newest_end - timedelta(weeks=weeks_back)
        start = end - timedelta(days=13)
        cohorts.append({
            'name': start.isoformat(),
            'dimension': 'firstSessionDate',
            'dateRange': {'startDate': start.isoformat(), 'endDate': end.isoformat()},
        })
    rows = run_report(session, {
        'dimensions': [{'name': 'cohort'}, {'name': 'cohortNthDay'}],
        'metrics': [{'name': 'cohortTotalUsers'}, {'name': 'cohortActiveUsers'}],
        'cohortSpec': {
            'cohorts': cohorts,
            'cohortsRange': {'granularity': 'DAILY', 'startOffset': 0, 'endOffset': 7},
        },
    })
    if not rows:
        print('No rows returned.')
        return
    sizes = {name: int(total) for name, _, total, _ in rows}
    active = {(name, int(day)): int(users) for name, day, _, users in rows}
    print('Cohort | Size | D1 users (%) | D2 users (%) | D7 users (%)')
    for cohort in cohorts:
        name = cohort['name']
        size = sizes.get(name, 0)
        counts = [active.get((name, day), 0) for day in (1, 2, 7)]
        cells = [f'{users} ({percent(users, size)})' for users in counts]
        dates = cohort['dateRange']
        print(' | '.join([f"{name} to {dates['endDate']}", str(size), *cells]))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--days', type=int, default=28, help='Days including today (default: 28)')
    args = parser.parse_args()
    if args.days < 1:
        parser.error('--days must be positive')
    key_path = os.environ.get('GA_SA_KEY')
    if not key_path:
        parser.error('Set GA_SA_KEY to the service-account JSON file path.')

    from google.auth.transport.requests import AuthorizedSession
    from google.oauth2 import service_account

    credentials = service_account.Credentials.from_service_account_file(
        key_path, scopes=[SCOPE],
    )
    with AuthorizedSession(credentials) as session:
        print(f'1. Funnel, last {args.days} days (users by event)')
        rows = rep(session, args.days, ('eventName',), ('activeUsers',), ev(FUNNEL))
        if rows:
            users = {name: int(count) for name, count in rows}
            base = users.get('first_open', 0)
            print('Event | Users | % of first_open')
            for name in FUNNEL:
                count = users.get(name, 0)
                print(f'{name} | {count} | {percent(count, base)}')
        else:
            print('No rows returned.')

        print_retention(session)
        breakdowns = (
            ('echo_start', ('customEvent:output', 'customEvent:mode')),
            ('echo_latency', ('customEvent:output', 'customEvent:latency_bucket')),
            ('recording_share', ('customEvent:share_from', 'customEvent:share_result')),
            (None, ('customUser:echo_sessions',)),
            ('echo_stop', ('customEvent:reason',)),
        )
        for number, (event, dimensions) in enumerate(breakdowns, 3):
            labels = [dimension.split(':')[1] for dimension in dimensions]
            print(f'\n{number}. {event or "Users"} by {" × ".join(labels)}')
            metrics = ('activeUsers', 'eventCount') if event else ('activeUsers',)
            rows = rep(session, args.days, dimensions, metrics, ev([event]) if event else None)
            if not rows:
                print('No rows returned.')
                continue
            print(' | '.join([*labels, *metrics]))
            for row in rows:
                print(' | '.join(row))


if __name__ == '__main__':
    main()
