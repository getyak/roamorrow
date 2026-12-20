#!/usr/bin/env python3
"""Validate literal, project-scoped runtime configuration without printing it."""
import argparse
import os
from pathlib import Path
import re
import stat
import urllib.parse

ALLOWED={'HARNESS_PERSONAL_SYNC_KEY','POSTGRES_USER','POSTGRES_DB','POSTGRES_PASSWORD','HARNESS_DATABASE_URL','SUPABASE_URL','SUPABASE_ANON_KEY','HARNESS_RATE_LIMIT_PER_MIN','HARNESS_MAX_CONCURRENT_PER_USER','HARNESS_MAX_CONCURRENT_TOTAL'}
REQUIRED={'POSTGRES_USER','POSTGRES_DB','POSTGRES_PASSWORD','HARNESS_DATABASE_URL'}
ALLOWED |= {'HARNESS_FIRST_PARTY_AUTH', 'HARNESS_APPLE_CLIENT_ID', 'HARNESS_AUTH_PROXY_IP', 'DEEPSEEK_API_KEY', 'TAVILY_API_KEY', 'TIKHUB_API_KEY'}
VOICE = {'DOUBAO_ASR_APP_ID', 'DOUBAO_ASR_ACCESS_TOKEN', 'HARNESS_DOUBAO_ACCOUNT'}
ALLOWED |= VOICE
ALLOWED |= {'GOOGLE_ROUTES_API_KEY', 'HARNESS_GOOGLE_ROUTES_ACCOUNT'}
BRIEF_APNS = {'HARNESS_DAILY_BRIEF_APNS_TEAM', 'HARNESS_DAILY_BRIEF_APNS_KEY_ID',
              'HARNESS_DAILY_BRIEF_APNS_TOPIC', 'HARNESS_DAILY_BRIEF_APNS_KEY_BASE64'}
APNS_SANDBOX = {'HARNESS_DAILY_BRIEF_APNS_SANDBOX_KEY_ID', 'HARNESS_DAILY_BRIEF_APNS_SANDBOX_KEY_BASE64'}
BRIEF_WORKER = {'HARNESS_DAILY_BRIEF_WORKER_URL', 'HARNESS_DAILY_BRIEF_WORKER_TOKEN'}
BRIEF_OVERPASS = {'HARNESS_DAILY_BRIEF_OVERPASS_URL', 'HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL',
                  'HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS'}
ALLOWED |= {'HARNESS_COMPANION_OVERPASS_REGION_URL', 'HARNESS_COMPANION_OVERPASS_BOUNDS'}
ALLOWED |= APNS_SANDBOX | BRIEF_APNS | BRIEF_WORKER | BRIEF_OVERPASS | {'HARNESS_DAILY_BRIEF_ENABLED', 'HARNESS_MODEL_PROVIDER', 'HARNESS_COMPANION_RUNTIME'}
MODEL_SERVICE_KEYS = {'HARNESS_MODEL_WEB_TOKEN', 'HARNESS_MODEL_BOT_TOKEN', 'HARNESS_MODEL_CITY_TOKEN'}
ALLOWED |= MODEL_SERVICE_KEYS


def validate_daily_brief(values):
    runtime = values.get('HARNESS_COMPANION_RUNTIME', '')
    if runtime not in {'', 'dsh_deepseek', 'dsh_openai'}:
        raise ValueError('unsupported Companion runtime')
    if runtime.startswith('dsh_') and not all(values.get(key) for key in BRIEF_WORKER):
        raise ValueError('DSH needs the private Agent worker')
    model_provider = values.get('HARNESS_MODEL_PROVIDER', '')
    if model_provider not in {'', 'deepseek', 'openai_agents'}:
        raise ValueError('unsupported model provider')
    if model_provider == 'openai_agents' and not all(values.get(key) for key in BRIEF_WORKER):
        raise ValueError('the OpenAI model relay needs the private agent worker')
    service_tokens = [values[key] for key in MODEL_SERVICE_KEYS if values.get(key)]
    if service_tokens and (model_provider != 'openai_agents' or len(set(service_tokens)) != len(service_tokens)
                           or any(not re.fullmatch(r'[a-f0-9]{64}', token) for token in service_tokens)):
        raise ValueError('model service credentials must be distinct generated tokens')
    enabled = values.get('HARNESS_DAILY_BRIEF_ENABLED', 'false')
    if enabled not in {'true', 'false'}:
        raise ValueError('daily brief enable flag must be true or false')
    if any(values.get(k) for k in APNS_SANDBOX) and not all(values.get(k) for k in BRIEF_APNS | APNS_SANDBOX):
        raise ValueError('sandbox APNs requires the production configuration and both sandbox fields')
    for group in (BRIEF_APNS, BRIEF_WORKER):
        configured = {key for key in group if values.get(key)}
        if configured and configured != group:
            raise ValueError('incomplete daily brief provider configuration')
    primary = values.get('HARNESS_DAILY_BRIEF_OVERPASS_URL')
    fallback = values.get('HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL')
    fallback_destinations = values.get('HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS')
    if bool(fallback) != bool(fallback_destinations) or (fallback and (not primary or fallback == primary)):
        raise ValueError('daily brief needs a distinct fallback and its covered destinations')
    if fallback_destinations and any(not (0 < len(city.strip()) <= 100) for city in fallback_destinations.split(',')):
        raise ValueError('daily brief fallback destinations must be a comma-separated list of cities')
    region = values.get('HARNESS_COMPANION_OVERPASS_REGION_URL')
    bounds = values.get('HARNESS_COMPANION_OVERPASS_BOUNDS')
    if bool(region) != bool(bounds) or (region and (not primary or region == primary)):
        raise ValueError('a distinct regional endpoint and coverage bounds are required')
    if bounds:
        west, south, east, north = map(float, bounds.split(','))
        if not (-180 <= west < east <= 180 and -90 <= south < north <= 90):
            raise ValueError('invalid coverage bounds')
    for overpass in filter(None, (primary, fallback, region)):
        endpoint = urllib.parse.urlsplit(overpass)
        if endpoint.scheme != 'https' or not endpoint.hostname or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment or not endpoint.path.endswith('/interpreter'):
            raise ValueError('daily brief requires an HTTPS Overpass interpreter')
    if values.get('HARNESS_DAILY_BRIEF_WORKER_URL'):
        endpoint = urllib.parse.urlsplit(values['HARNESS_DAILY_BRIEF_WORKER_URL'])
        if (not endpoint.hostname or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment
                or endpoint.path not in {'', '/'} or endpoint.scheme not in {'https', 'http'}
                or endpoint.scheme == 'http' and endpoint.hostname != 'agent-worker'):
            raise ValueError('unsupported daily brief worker origin')
        if not re.fullmatch(r'[A-Za-z0-9_-]{32,160}', values['HARNESS_DAILY_BRIEF_WORKER_TOKEN']):
            raise ValueError('daily brief peer token must be URL-safe')


def load_runtime(path):
    p=Path(path)
    s=p.stat()
    if not p.is_absolute() or p.is_symlink() or not p.is_file() or s.st_uid!=os.getuid() or stat.S_IMODE(s.st_mode)!=0o600:
        raise ValueError('runtime file must be owned, absolute, regular and mode0600')
    values={}
    for line in p.read_text().splitlines():
        if not line.strip() or line.startswith('#'):continue
        if line!=line.strip() or not re.fullmatch(r'[A-Z][A-Z0-9_]*=[^\r\n]*',line):raise ValueError('noncanonical runtime line')
        key,_,value=line.partition('=')
        if key not in ALLOWED or key in values:raise ValueError('unsupported or duplicate runtime key: '+key)
        if any(c in value for c in ['$','"',"'",'#']):raise ValueError('runtime values must be literal and unquoted')
        values[key]=value
    if any(not values.get(key) for key in REQUIRED):raise ValueError('required runtime field missing')
    for key in ['POSTGRES_USER','POSTGRES_DB']:
        if not re.fullmatch(r'[a-z][a-z0-9_]{0,30}',values[key]):raise ValueError('invalid database identifier')
    if not re.fullmatch(r'[A-Za-z0-9_-]{32,128}',values['POSTGRES_PASSWORD']):raise ValueError('generated URL-safe database password required')
    expected='postgres://'+values['POSTGRES_USER']+':'+values['POSTGRES_PASSWORD']+'@db:5432/'+values['POSTGRES_DB']+'?sslmode=disable'
    if values['HARNESS_DATABASE_URL']!=expected:raise ValueError('private database must be the dedicated Compose service')
    account_mode = values.get('HARNESS_FIRST_PARTY_AUTH', 'false')
    if account_mode not in {'true', 'false'}:
        raise ValueError('Invalid first-party account mode')
    if account_mode == 'true':
        if values.get('SUPABASE_URL') or values.get('SUPABASE_ANON_KEY'):
            raise ValueError('First-party account mode requires only the Roamorrow backend')
        if values.get('HARNESS_APPLE_CLIENT_ID') and not re.fullmatch(r'[A-Za-z0-9.\-]{1,150}', values['HARNESS_APPLE_CLIENT_ID']):
            raise ValueError('Invalid Apple application identifier')
    else:
        if {'DEEPSEEK_API_KEY', 'TAVILY_API_KEY', 'TIKHUB_API_KEY', 'GOOGLE_ROUTES_API_KEY'}.intersection(values):
            raise ValueError('Provider keys are only allowed with first-party account auth')
        if not values.get('SUPABASE_URL') or not values.get('SUPABASE_ANON_KEY'):
            raise ValueError('Legacy account configuration missing')
        origin=urllib.parse.urlsplit(values['SUPABASE_URL'])
        if origin.scheme!='https' or not origin.hostname or not origin.hostname.endswith('.supabase.co') or origin.username or origin.password or origin.path not in ['', '/'] or origin.query or origin.fragment:
            raise ValueError('approved Supabase HTTPS origin required')
    for key,maximum in [('HARNESS_RATE_LIMIT_PER_MIN',6),('HARNESS_MAX_CONCURRENT_PER_USER',2),('HARNESS_MAX_CONCURRENT_TOTAL',8)]:
        if key in values and (not values[key].isdigit() or not 1<=int(values[key])<=maximum):raise ValueError('public beta limit exceeds reviewed maximum: '+key)
    if VOICE.intersection(values):
        if account_mode != 'true' or not all(values.get(k) for k in VOICE) or not re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', values['HARNESS_DOUBAO_ACCOUNT']):
            raise ValueError('Doubao requires first-party auth, both credentials and an authorized account UUID')
    if 'HARNESS_GOOGLE_ROUTES_ACCOUNT' in values:
        if not values.get('GOOGLE_ROUTES_API_KEY') or not re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', values['HARNESS_GOOGLE_ROUTES_ACCOUNT']):
            raise ValueError('Google Routes account requires an API key and a lowercase account UUID')
    if 'HARNESS_PERSONAL_SYNC_KEY' in values and not re.fullmatch(r'[A-Za-z0-9+/]{43}=', values['HARNESS_PERSONAL_SYNC_KEY']):
        raise ValueError('invalid personal data encryption key')
    validate_daily_brief(values)
    return values


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('file');args=parser.parse_args()
    try:load_runtime(args.file)
    except (ValueError,OSError):raise SystemExit('Private runtime configuration rejected; values withheld')
    print('Private runtime configuration validated; values withheld')
